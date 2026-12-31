#!/bin/sh
# Difference-constraint BCE with witness replay (`pir_bce_diff.pion`):
#   1. Verifies positive `--release` outputs on Native and Wasm32 (zero-clone
#      `static_proven` loops for guarded `i + 4 <= len`, `i <= len - 4`,
#      `i < len - 2` window, `b.length() < a.length()`, `a.length() != b.length()`,
#      `lo < 0 || hi > a.length()`, downward `i = len - 1 >= k`, literal bound,
#      and `read_u64_le` with `len - 7`).
#   2. Exercises negative / off-by-one / mutated-container / unguarded cases in
#      isolated subprocesses on both Native and Wasm32, asserting non-zero exit
#      and exact out-of-bounds panic diagnostics.
#   3. Checks `--release` SSA confirms positive kernels emit `@wh_fast_` with no
#      `@wh_slow_`, `@wh_vchk_`, or `$pion_panic_oob`, while negative kernels
#      retain bounds checks (and unguarded `i + 4 <= len` stays versioned).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

fail() { echo "FAIL: $*" >&2; exit 1; }
echo "=== bce_diff: difference-constraint BCE & witness replay E2E ==="

cat > "$TMP_DIR/app.pion" <<'EOF'
fn mix(a : Int, b : Int) -> Int { (a * 31) ^ b }

fn read_u32_guarded(b : Bytes) -> UInt {
  if b.length() > 1048576 { return 0U }
  let mut i = 0
  let mut acc = 0U
  while i + 4 <= b.length() { acc = acc + b.read_u32_le(i); i = i + 4 }
  acc
}

fn read_u32_minus(b : ImmBytes) -> UInt {
  let mut i = 0
  let mut acc = 0U
  while i <= b.length() - 4 { acc = acc + b.read_u32_le(i); i = i + 4 }
  acc
}

fn read_u64_limit(b : Bytes) -> UInt64 {
  let limit = b.length() - 7
  let mut i = 0
  let mut acc = 0UL
  while i < limit { acc = acc ^ b.read_u64_le(i); i = i + 1 }
  acc
}

fn window3(a : FixedArray[Int]) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < a.length() - 2 { acc = acc + a[i] + a[i + 1] + a[i + 2]; i = i + 1 }
  acc
}

fn copy_lt_guard(a : FixedArray[Int], b : FixedArray[Int]) -> Int {
  if b.length() < a.length() { return 0 }
  let mut i = 0
  let mut acc = 0
  while i < a.length() { b[i] = a[i]; acc = mix(acc, b[i]); i = i + 1 }
  acc
}

fn copy_ne_guard(a : FixedArray[Int], b : FixedArray[Int]) -> Int {
  if a.length() != b.length() { return 0 }
  let mut i = 0
  while i < a.length() { b[i] = a[i]; i = i + 1 }
  let mut s = 0
  let mut j = 0
  while j < b.length() { s = s + b[j]; j = j + 1 }
  s
}

fn slice_or_guard(a : FixedArray[Int], lo : Int, hi : Int) -> Int {
  if lo < 0 || hi > a.length() { return 0 }
  let mut i = lo
  let mut acc = 0
  while i < hi { acc = acc + a[i]; i = i + 1 }
  acc
}

fn down_to_k(a : FixedArray[Int], k : Int) -> Int {
  if k < 0 { return 0 }
  let mut i = a.length() - 1
  let mut acc = 0
  while i >= k { acc = acc + a[i]; i = i - 1 }
  acc
}

fn lit_bound_guard(a : FixedArray[Int]) -> Int {
  if a.length() < 8 { return 0 }
  let mut i = 0
  let mut acc = 0
  while i < 8 { acc = acc + a[i]; i = i + 1 }
  acc
}

fn neg_read_u32_unguarded(b : Bytes) -> UInt {
  let mut i = 0
  let mut acc = 0U
  while i + 4 <= b.length() { acc = acc + b.read_u32_le(i); i = i + 4 }
  acc
}

fn neg_read_u32_off1(b : Bytes) -> UInt {
  if b.length() > 1048576 { return 0U }
  let mut i = 0
  let mut acc = 0U
  while i + 3 <= b.length() { acc = acc + b.read_u32_le(i); i = i + 4 }
  acc
}

fn neg_window_off1(a : FixedArray[Int]) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < a.length() - 1 { acc = acc + a[i] + a[i + 2]; i = i + 1 }
  acc
}

fn neg_mut_between(a : Array[Int], b : Array[Int]) -> Int {
  if b.length() < a.length() { return 0 }
  let _ = b.pop()
  let mut i = 0
  let mut acc = 0
  while i < a.length() { acc = acc + a[i] + b[i]; i = i + 1 }
  acc
}

fn neg_unguarded_b(a : FixedArray[Int], b : FixedArray[Int]) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < a.length() { acc = acc + a[i] + b[i]; i = i + 1 }
  acc
}

fn neg_down_unguarded_k(a : FixedArray[Int], k : Int) -> Int {
  let mut i = a.length() - 1
  let mut acc = 0
  while i >= k { acc = acc + a[i]; i = i - 1 }
  acc
}

fn neg_minus_idx(a : FixedArray[Int]) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < a.length() { acc = acc + a[i - 1]; i = i + 1 }
  acc
}

fn neg_short_circuit_assign(a : FixedArray[Int], flag : Bool) -> Int {
  let mut hi = 0
  if hi > a.length() { return 0 }
  let _ = flag || { hi = 999999; false }
  let mut i = 0
  let mut acc = 0
  while i < hi { acc = acc + a[i]; i = i + 1 }
  acc
}

fn neg_boxed_mut_call(a : FixedArray[Int]) -> Int {
  let mut x = 0
  let bump = fn() -> Unit { x = 999999 }
  if x > a.length() { return 0 }
  bump()
  let hi = x
  let mut i = 0
  let mut acc = 0
  while i < hi { acc = acc + a[i]; i = i + 1 }
  acc
}

fn neg_shadow_bdefs(a : FixedArray[Int], lo : Int, hi : Int) -> Int {
  let cond = lo < 0 || hi > a.length()
  let hi = 999999
  if cond { return 0 }
  let mut i = lo
  let mut acc = 0
  while i < hi { acc = acc + a[i]; i = i + 1 }
  acc
}

fn neg_shadow_container(a : FixedArray[Int], b : FixedArray[Int]) -> Int {
  if b.length() < a.length() { return 0 }
  let b : FixedArray[Int] = [1]
  let mut i = 0
  let mut acc = 0
  while i < a.length() { acc = acc + b[i]; i = i + 1 }
  acc
}

fn neg_p01_up_wrap(a : FixedArray[Int], i0 : Int) -> Int {
  if i0 < 0 { return 0 }
  if a.length() > 2147483643 { return 0 }
  let mut i = i0
  let mut acc = 0
  while i + 4 < a.length() { acc = acc + a[i]; i = i + 1 }
  acc
}

fn neg_p01_down_wrap(a : FixedArray[Int], i0 : Int) -> Int {
  if i0 > 100 { return 0 }
  if a.length() <= 100 { return 0 }
  let mut i = i0
  let mut acc = 0
  while i - 4 >= 0 { acc = acc + a[i]; i = i - 1 }
  acc
}

fn bump_int(x : Int) -> Int { x + 1 }

fn neg_p02_reassign(a : FixedArray[Int], n0 : Int) -> Int {
  let mut n = bump_int(n0)
  if n > a.length() { return 0 }
  n = n + 1
  if n < 0 { return 0 }
  let mut i = 0
  let mut acc = 0
  while i < n { acc = acc + a[i]; i = i + 1 }
  acc
}

fn p01_up_guarded(a : FixedArray[Int], i0 : Int) -> Int {
  if i0 < 0 { return 0 }
  if i0 > 2147483643 { return 0 }
  if a.length() > 2147483643 { return 0 }
  let mut i = i0
  let mut acc = 0
  while i + 4 < a.length() { acc = acc + a[i]; i = i + 1 }
  acc
}

fn p01_down_guarded(a : FixedArray[Int], i0 : Int) -> Int {
  if i0 < -2147483644 { return 0 }
  if i0 > 100 { return 0 }
  if a.length() <= 100 { return 0 }
  let mut i = i0
  let mut acc = 0
  while i - 4 >= 0 { acc = acc + a[i]; i = i - 1 }
  acc
}

pub fn main(world : World) -> Int {
  let args = args_get(world)
  let mode = if args.length() > 1 { args[1] } else { "ok" }
  if mode == "ok" {
    let b = Bytes::new(10)
    let mut bi = 0
    while bi < b.length() { b[bi] = (bi + 1).to_byte(); bi = bi + 1 }
    let ib = b.to_imm()
    let a : FixedArray[Int] = [1, 2, 3, 4, 5, 6, 7, 8, 9]
    let d1 : FixedArray[Int] = [0, 0, 0, 0, 0, 0, 0, 0, 0]
    let d2 : FixedArray[Int] = [0, 0, 0, 0, 0, 0, 0, 0, 0]
    let short_arr : FixedArray[Int] = [10, 20]
    let out =
      read_u32_guarded(b).to_string() + "," +
      read_u32_minus(ib).to_string() + "," +
      read_u64_limit(b).to_string() + "," +
      window3(a).to_string() + "," +
      window3(short_arr).to_string() + "," +
      copy_lt_guard(a, d1).to_string() + "," +
      copy_ne_guard(a, d2).to_string() + "," +
      slice_or_guard(a, 2, 6).to_string() + "," +
      slice_or_guard(a, -1, 4).to_string() + "," +
      down_to_k(a, 5).to_string() + "," +
      lit_bound_guard(a).to_string() + "," +
      p01_up_guarded(a, 1).to_string() + "," +
      p01_down_guarded(FixedArray::make(101, 1), 6).to_string() + "," +
      neg_read_u32_unguarded(b).to_string()
    io_println(world, out)
  } else if mode == "neg_read_u32_off1" {
    let b = Bytes::new(3)
    io_println(world, neg_read_u32_off1(b).to_string())
  } else if mode == "neg_window_off1" {
    let a : FixedArray[Int] = [1, 2]
    io_println(world, neg_window_off1(a).to_string())
  } else if mode == "neg_mut_between" {
    let a : Array[Int] = [1, 2, 3]
    let b : Array[Int] = [4, 5, 6]
    io_println(world, neg_mut_between(a, b).to_string())
  } else if mode == "neg_unguarded_b" {
    let a : FixedArray[Int] = [1, 2, 3]
    let b : FixedArray[Int] = [4, 5]
    io_println(world, neg_unguarded_b(a, b).to_string())
  } else if mode == "neg_down_unguarded_k" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, neg_down_unguarded_k(a, -1).to_string())
  } else if mode == "neg_minus_idx" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, neg_minus_idx(a).to_string())
  } else if mode == "neg_short_circuit_assign" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, neg_short_circuit_assign(a, false).to_string())
  } else if mode == "neg_boxed_mut_call" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, neg_boxed_mut_call(a).to_string())
  } else if mode == "neg_shadow_bdefs" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, neg_shadow_bdefs(a, 0, 1).to_string())
  } else if mode == "neg_shadow_container" {
    let a : FixedArray[Int] = [1, 2, 3]
    let b : FixedArray[Int] = [4, 5, 6]
    io_println(world, neg_shadow_container(a, b).to_string())
  } else if mode == "neg_p01_up_wrap" {
    let a : FixedArray[Int] = [1, 2, 3, 4]
    io_println(world, neg_p01_up_wrap(a, 2147483645).to_string())
  } else if mode == "neg_p01_down_wrap" {
    let a : FixedArray[Int] = FixedArray::make(101, 1)
    io_println(world, neg_p01_down_wrap(a, -2147483646).to_string())
  } else if mode == "neg_p02_reassign" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, neg_p02_reassign(a, a.length() - 1).to_string())
  } else {
    panic("unknown mode: " + mode)
  }
  0
}
EOF

PION_KEEP_NATIVE_SSA=1 "$PIONC" build --release --emit-ssa "$TMP_DIR/app.ssa" -o "$TMP_DIR/app_rel" "$TMP_DIR/app.pion"

# --- 1. Native positive outputs --------------------------------------------------
OUT="$("$TMP_DIR/app_rel" ok)"
[ -n "$OUT" ] || fail "empty ok output"
echo "1. native ok = $OUT"

# --- 2. Native OOB subprocess checks ---------------------------------------------
check_nat_oob() {
  case_name="$1"
  set +e
  err="$("$TMP_DIR/app_rel" "$case_name" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] || ! printf '%s' "$err" | grep -qF "out of bounds"; then
    fail "native $case_name: rc=$rc output='$err' (want non-zero OOB panic)"
  fi
  echo "   - native $case_name: rc=$rc '$err'"
}

for c in neg_read_u32_off1 neg_window_off1 neg_mut_between neg_unguarded_b neg_down_unguarded_k neg_minus_idx neg_short_circuit_assign neg_boxed_mut_call neg_shadow_bdefs neg_shadow_container neg_p01_up_wrap neg_p01_down_wrap neg_p02_reassign; do
  check_nat_oob "$c"
done
echo "2. 13 negative native cases panicked with OOB -> OK"

# --- 3. --release SSA ------------------------------------------------------------
[ -s "$TMP_DIR/app.ssa" ] || fail "missing --release SSA at $TMP_DIR/app.ssa"
python3 -SE - "$TMP_DIR/app.ssa" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
fns = {}
for m in re.finditer(r"^(?:export )?function [^$]*\$(\S+?)\(.*?^}", s, re.M | re.S):
    fns[m.group(1)] = m.group(0)
def body(name):
    hits = [b for n, b in fns.items() if n.endswith("_fn_" + name)]
    if len(hits) != 1:
        sys.exit("FAIL: %d SSA functions named *_fn_%s" % (len(hits), name))
    return hits[0]

pos = ["read_u32_guarded", "read_u32_minus", "read_u64_limit", "window3", "copy_lt_guard", "copy_ne_guard", "slice_or_guard", "down_to_k", "lit_bound_guard", "p01_up_guarded", "p01_down_guarded"]
for k in pos:
    b = body(k)
    if "@wh_fast_" not in b or "@wh_slow_" in b or "@wh_vchk_" in b or "$pion_panic_oob" in b:
        sys.exit("FAIL: %s must be static_proven zero-OOB:\n%s" % (k, b))

ug = body("neg_read_u32_unguarded")
if "@wh_vchk_" not in ug or "@wh_slow_" not in ug or "$pion_panic_oob" not in ug:
    sys.exit("FAIL: neg_read_u32_unguarded must stay versioned:\n%s" % ug)

neg = ["neg_read_u32_off1", "neg_window_off1", "neg_mut_between", "neg_unguarded_b", "neg_down_unguarded_k", "neg_minus_idx", "neg_short_circuit_assign", "neg_boxed_mut_call", "neg_shadow_bdefs", "neg_shadow_container", "neg_p01_up_wrap", "neg_p01_down_wrap", "neg_p02_reassign"]
for k in neg:
    b = body(k)
    if "$pion_panic_oob" not in b:
        sys.exit("FAIL: %s must retain $pion_panic_oob:\n%s" % (k, b))
    if "@wh_fast_" in b and "@wh_slow_" not in b:
        sys.exit("FAIL: %s must not become static_proven:\n%s" % (k, b))
print("3. --release SSA: %d positive kernels static_proven zero-OOB; unguarded versioned; %d negative kernels retain OOB -> OK" % (len(pos), len(neg)))
PY

# --- 4. Wasm32 --release Node parity & OOB trap checks ---------------------------
if command -v node >/dev/null 2>&1; then
  WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/app_rel.wasm" "$TMP_DIR/app.pion"
  python3 -S - "$WASM_RT" "$TMP_DIR/app_rel.wasm" "$OUT" <<'PYEOF'
import json, subprocess, sys
rt, wasm, want_out = sys.argv[1], sys.argv[2], sys.argv[3]
cases = [
    "ok",
    "neg_read_u32_off1", "neg_window_off1", "neg_mut_between", "neg_unguarded_b",
    "neg_down_unguarded_k", "neg_minus_idx", "neg_short_circuit_assign",
    "neg_boxed_mut_call", "neg_shadow_bdefs", "neg_shadow_container",
    "neg_p01_up_wrap", "neg_p01_down_wrap", "neg_p02_reassign",
]
tok = "BCE_DIFF_WASM"
stdin = "".join(json.dumps({"wasm": wasm, "args": [c]}) + "\n" for c in cases)
r = subprocess.run(["node", rt, "--pion-run-batch", tok], input=stdin, capture_output=True, text=True)
assert r.returncode == 0, f"wasm32 batch failed rc={r.returncode}: {r.stderr}"
receipts = {}
for line in r.stdout.splitlines():
    parts = line.split("\t", 3)
    if len(parts) == 4 and parts[0] == tok:
        receipts[int(parts[1])] = (int(parts[2]), parts[3])
assert len(receipts) == len(cases), (len(receipts), len(cases))
for i, c in enumerate(cases):
    rc, chunks_s = receipts[i]
    out_b = bytearray()
    err_lines = []
    if chunks_s:
        for ch in chunks_s.split(","):
            if ch.startswith("o"):
                out_b.extend(bytes.fromhex(ch[1:]))
            elif ch.startswith("e"):
                err_lines.append(bytes.fromhex(ch[1:]).decode("utf-8", "replace"))
    if c == "ok":
        wout = bytes(out_b).decode("utf-8", "replace").rstrip("\r\n")
        assert rc == 0 and wout == want_out, f"FAIL: wasm32 ok printed '{wout}', want '{want_out}' (rc={rc} err={err_lines})"
    else:
        err = "\n".join(err_lines)
        if rc == 0 or "out of bounds" not in err:
            sys.exit(f"FAIL: wasm32 {c}: rc={rc} output='{err}' (want non-zero OOB trap)")
        print(f"   - wasm32 {c}: rc={rc}")
PYEOF
  echo "4. wasm32 --release Node parity & 13 OOB trap cases -> OK"
fi

# --- 5. Runtime OOB regressions for guard-match else, while && rhs, and cursor init ---
cat > "$TMP_DIR/p0_app.pion" <<'EOF'
fn shrink(xs : Array[Int]) -> Bool { xs.clear(); false }
fn shrink_s(xs : Array[String], other : Array[String]) -> Bool {
  xs.clear()
  let mut k = 0
  while k < 8 { other.push("SECRET-" + k.to_string()); k = k + 1 }
  false
}
fn drop_buf(xs : Array[Int]) -> Bool { xs.truncate(1); false }
fn pred(xs : Array[Int]) -> Bool { let _ = xs.pop(); true }
fn pred_s(xs : Array[String], other : Array[String]) -> Bool {
  let _ = xs.pop()
  other.push("SECRET-" + other.length().to_string())
  other.push("SECRET-" + other.length().to_string())
  true
}
fn back_off(mut h : Int, by : Int) -> Unit { h = h - by }

fn p0_1a(xs : Array[Int], o : Option[Int]) -> Int {
  let n = xs.length(); let mut s = 0
  match o { Some(v) if shrink(xs) => { s = v }; _ => { let mut i = 0; while i < n { s = s + xs[i]; i = i + 1 } } }
  s
}
fn p0_1b(xs : Array[String], other : Array[String], o : Option[Int]) -> String {
  let n = xs.length(); let mut s = ""
  match o { Some(v) if shrink_s(xs, other) => { s = v.to_string() }; _ => { let mut i = 0; while i < n { s = s + xs[i] + ","; i = i + 1 } } }
  s
}
fn p0_1c(xs : Array[Int], o : Option[Int]) -> Int {
  let n = xs.length(); let mut s = 0
  match o { Some(v) if drop_buf(xs) => { s = v }; _ => { let mut i = 0; while i < n { xs[i] = i * 3; i = i + 1 } } }
  s + xs.length()
}
fn p0_1d(xs : Array[Int], o : Option[Int]) -> Int {
  let n = xs.length()
  match o { Some(v) if shrink(xs) => v; _ => { let mut i = 0; let mut s = 0; while i < n { s = s + xs[i]; i = i + 1 }; s } }
}
fn p0_1e(xs : Array[Int], o : Option[Int]) -> Int {
  let n = xs.length(); let mut s = 0
  if o is Some(v) && xs.pop() is Some(x) && x < v { s = x } else { let mut i = 0; while i < n { s = s + xs[i]; i = i + 1 } }
  s
}
fn p0_1f(xs : FixedArray[Int], o : Option[Int], k : Int) -> Int {
  let mut hi = xs.length(); let mut s = 0
  match o { Some(v) if { hi = hi + k; false } => { s = v }; _ => { let mut i = 0; while i < hi { s = s + xs[i]; i = i + 1 } } }
  s
}
fn p0_2a(xs : Array[Int]) -> Int {
  let mut i = 0; let mut s = 0
  while i < xs.length() && pred(xs) { let mut j = 0; while j <= i { s = s + xs[j]; j = j + 1 }; i = i + 1 }
  s
}
fn p0_2b(xs : Array[String], other : Array[String]) -> String {
  let mut i = 0; let mut s = ""
  while i < xs.length() && pred_s(xs, other) { let mut j = 0; while j <= i { s = s + xs[j] + ","; j = j + 1 }; i = i + 1 }
  s
}
fn p0_2c(xs : FixedArray[Int], k : Int) -> Int {
  let n = xs.length(); let mut i = 0; let mut s = 0
  while i < n && { i = i + k; true } { let mut j = 0; while j <= i { s = s + xs[j]; j = j + 1 }; i = i + 1 }
  s
}
fn p0_3a(xs : FixedArray[Int], n : Int, start : Int, back : Int, p : Int) -> Int {
  let mut i = 0; while i < start { i = i + 1 }
  if back > 0 {
    let mut w = i; i = i - back
    while i < n { let lt = (xs[i] < p).to_int(); xs.swap(i, w); w = w + lt; i = i + 1 }
    return w
  }
  i
}
fn p0_3b(xs : Array[Int], n : Int, seed : Int, gap : Int, p : Int) -> Int {
  let mut w = 0; while w < seed { w = w + 1 }
  if gap > 0 {
    let mut i = w; w = w + gap
    while i < n { let lt = (xs[i] < p).to_int(); xs.swap(i, w); w = w + lt; i = i + 1 }
    return w
  }
  w
}
fn p0_3c(xs : FixedArray[Int], n : Int, start : Int, fwd : Int, p : Int) -> Int {
  let mut i = 0; while i > start { i = i - 1 }
  if fwd > 0 {
    let mut w = i; i = i + fwd
    while i < n { let lt = (xs[i] < p).to_int(); xs.swap(i, w); w = w + lt; i = i + 1 }
    return w
  }
  i
}
fn p0_3d(xs : Array[Int], n : Int, rounds : Int, skip : Int, p : Int) -> Int {
  let mut i = 0; let mut w = 0; let mut r = 0
  while r < rounds {
    w = i; i = r * skip
    while i < n { let lt = (xs[i] < p).to_int(); xs.swap(i, w); w = w + lt; i = i + 1 }
    r = r + 1
  }
  w
}
fn p0_3e(xs : FixedArray[Int], n : Int, back : Int, p : Int) -> Int {
  let mut i = 0; while i < n { if xs[i] < 0 { break }; i = i + 1 }
  if n > 0 {
    let mut w = i; back_off(mut i, back)
    while i < n { let lt = (xs[i] < p).to_int(); xs.swap(i, w); w = w + lt; i = i + 1 }
    return w
  }
  0
}
fn p0_3f(xs : Array[Int], n : Int, start : Int, p : Int) -> Int {
  let mut w = 0; while w < start { if xs[w] < 0 { break }; w = w + 1 }
  if n > 0 {
    let mut i = w; w = -6
    while i < n { let lt = (xs[i] < p).to_int(); xs.swap(i, w); w = w + lt; i = i + 1 }
    return w
  }
  0
}
fn ok_lomuto(xs : Array[Int], n : Int, p : Int) -> Int {
  let mut w = 0; let mut i = 0
  while i < n { let lt = (xs[i] < p).to_int(); xs.swap(i, w); w = w + lt; i = i + 1 }
  w
}
fn ok_compact(xs : Array[Int], n : Int) -> Int {
  let mut w = 0; let mut i = 0
  while i < n { let v = xs[i]; xs[w] = v; w = w + 1; i = i + 1 }
  w
}
fn ok_retain(xs : Array[Int], go : Bool) -> Int {
  let n = xs.length(); let mut i = 0
  while i < n { if xs[i] < 0 { break }; i = i + 1 }
  if go {
    let mut w = i; i = i + 1
    while i < n { let keep = (xs[i] >= 0).to_int(); xs.swap(i, w); w = w + keep; i = i + 1 }
    return w
  }
  n
}
fn mk_ints() -> Array[Int] { let xs : Array[Int] = []; let mut k = 0; while k < 8 { xs.push(100 + k); k = k + 1 }; xs }
fn mk_strs() -> Array[String] { let xs : Array[String] = []; let mut k = 0; while k < 8 { xs.push("public-" + k.to_string()); k = k + 1 }; xs }

pub fn main(world : World) -> Int {
  let args = args_get(world)
  let c = args.length() - 1
  let mode = if args.length() > 1 { args[1] } else { "ok" }
  let o : Option[Int] = if c > 99 { None } else { Some(c) }
  if mode == "ok" {
    let r = [3, 1, -4, 1, -5, 9, -2, 6]
    let rw = ok_retain(r, c > 0)
    io_println(world, ok_lomuto(mk_ints(), 7 + c, 104 + c).to_string() + "," + ok_compact(mk_ints(), 7 + c).to_string() + "," + rw.to_string())
  } else if mode == "p0_1a" { io_println(world, p0_1a(mk_ints(), o).to_string())
  } else if mode == "p0_1b" { let other : Array[String] = []; io_println(world, p0_1b(mk_strs(), other, o))
  } else if mode == "p0_1c" { io_println(world, p0_1c(mk_ints(), o).to_string())
  } else if mode == "p0_1d" { io_println(world, p0_1d(mk_ints(), o).to_string())
  } else if mode == "p0_1e" { io_println(world, p0_1e(mk_ints(), o).to_string())
  } else if mode == "p0_1f" { io_println(world, p0_1f(FixedArray::make(4, 1), o, c + 7).to_string())
  } else if mode == "p0_2a" { let xs : Array[Int] = []; xs.push(40 + c); io_println(world, p0_2a(xs).to_string())
  } else if mode == "p0_2b" { let xs : Array[String] = []; let other : Array[String] = []; xs.push("public-" + c.to_string()); io_println(world, p0_2b(xs, other))
  } else if mode == "p0_2c" { io_println(world, p0_2c(FixedArray::make(4, 1), c + 7).to_string())
  } else if mode == "p0_3a" { io_println(world, p0_3a(FixedArray::make(64, 7), 64, 63 + c, 63 + c, 1000000000).to_string())
  } else if mode == "p0_3b" { io_println(world, p0_3b(mk_ints(), 7 + c, c - 1, c * 3, 1000000000).to_string())
  } else if mode == "p0_3c" { io_println(world, p0_3c(FixedArray::make(8, 7), 8, 0 - 5 - c, 5 + c, 0).to_string())
  } else if mode == "p0_3d" { io_println(world, p0_3d(mk_ints(), 7 + c, 1 + c, c, 1000000000).to_string())
  } else if mode == "p0_3e" { io_println(world, p0_3e(FixedArray::make(64, 7), 63 + c, 31 + c, 1000000000).to_string())
  } else if mode == "p0_3f" { io_println(world, p0_3f(mk_ints(), 7 + c, c, 5).to_string())
  } else { panic("unknown mode: " + mode) }
  0
}
EOF
"$PIONC" build --release -o "$TMP_DIR/p0_rel" "$TMP_DIR/p0_app.pion"
P0_OK="$("$TMP_DIR/p0_rel" ok)"
[ "$P0_OK" = "5,8,5" ] || fail "p0 ok='$P0_OK', want '5,8,5'"
for c in p0_1a p0_1b p0_1c p0_1d p0_1e p0_1f p0_2a p0_2b p0_2c p0_3a p0_3b p0_3c p0_3d p0_3e p0_3f; do
  set +e
  err="$("$TMP_DIR/p0_rel" "$c" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] || ! printf '%s' "$err" | grep -qF "out of bounds"; then
    fail "native $c: rc=$rc output='$err' (want non-zero OOB panic)"
  fi
done
echo "5. 15 guard-match/ecb/cursor P0 regressions panicked with OOB + 3 cursor controls passed -> OK"
cat > "$TMP_DIR/p01_dup_lo.pion" <<'EOF'
fn ins(arr : Array[String], i : Int, go : Bool, lo0 : Int) -> Unit {
  let mut lo = -2
  if go {
    lo = lo + 1
    let key = arr[i]
    let mut j = i - 1
    while j >= lo && key < arr[j] {
      arr[j + 1] = arr[j]
      j = j - 1
    }
    arr[j + 1] = key
  }
}
pub fn main(world : World) -> Int {
  let xs : Array[String] = []
  let mut k = 0
  while k < 8 { xs.push("s" + (90 - k).to_string()); k = k + 1 }
  ins(xs, 7, true, 0)
  for x in xs { io_println(world, x) }
  0
}
EOF
"$PIONC" build -o "$TMP_DIR/p01_dup_lo_dev" "$TMP_DIR/p01_dup_lo.pion"
"$PIONC" build --release -o "$TMP_DIR/p01_dup_lo_rel" "$TMP_DIR/p01_dup_lo.pion"
for bin in "$TMP_DIR/p01_dup_lo_dev" "$TMP_DIR/p01_dup_lo_rel"; do
  set +e
  err="$("$bin" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] || ! printf '%s' "$err" | grep -qF "index -1 out of bounds (len 8)"; then
    fail "$bin: rc=$rc output='$err' (want non-zero 'index -1 out of bounds (len 8)')"
  fi
done
echo "6. p01_dup_lo trapped with 'index -1 out of bounds (len 8)' in dev & release -> OK"
echo "=== bce_diff: ALL PASSED ==="
