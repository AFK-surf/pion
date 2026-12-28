#!/bin/sh
# Downward counted loop BCE (`while iv >= low` / `while iv > low` with
# `iv = iv - step`, `pir_try_emit_while_bce`):
#   1. Verifies positive `--release` outputs including the `static_proven`
#      empty/singleton/multi-element paths and a versioned slow-path normal
#      return (`low = -1` with an early `break` at `i == 0`).
#   2. Exercises every critical slow-path / 32-bit wrap / OOB fallback in
#      isolated subprocesses, asserting non-zero exit and the exact
#      `index <idx> out of bounds (len <len>)` diagnostic:
#      - `cond_k_underflow`: trailing decrement wraps `i - 5` positive on iter 2
#      - `entry_wrap`: `start = -2147483648` wraps `i - 5 >= 0` at loop entry
#      - `upper_oob` / `lower_oob`: `start = len, low = 0` and `low = -1`
#      - `rhs_adj_wrap`: `low = 2147483647` wraps `low + 1` to `INT32_MIN`
#      - `shrunk`: `a.pop()` between `n = a.length()` and the loop
#   3. Checks `--release` SSA confirms each guarded kernel emits `@wh_vchk_` +
#      `@wh_slow_` with a check-free fast loop, and `static_ge` emits a
#      `static_proven` zero-OOB fast loop with no `@wh_slow_`.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

fail() { echo "FAIL: $*" >&2; exit 1; }
echo "=== downward_bce: downward counted loop BCE slow-path & wrap E2E ==="

cat > "$TMP_DIR/app.pion" <<'EOF'
fn static_ge(a : FixedArray[Int]) -> Int {
  let mut i = a.length() - 1
  let mut acc = 0
  while i >= 0 {
    acc = acc * 31 + a[i]
    i = i - 1
  }
  acc
}

fn cond_k_underflow(a : FixedArray[Int], start : Int, low : Int) -> Int {
  let mut i = start
  let mut acc = 0
  while i - 5 >= low {
    acc = acc + a[i]
    i = i - 2147483647
  }
  acc
}

fn entry_wrap(a : FixedArray[Int], start : Int) -> Int {
  let mut i = start
  let mut acc = 0
  while i - 5 >= 0 {
    acc = acc + a[i]
    i = i - 1
  }
  acc
}

fn range_ver(a : FixedArray[Int], start : Int, low : Int) -> Int {
  let mut i = start
  let mut acc = 0
  while i >= low {
    acc = acc + a[i]
    i = i - 1
  }
  acc
}

fn rhs_adj_wrap(a : FixedArray[Int], start : Int, low : Int) -> Int {
  let mut i = start
  let mut acc = 0
  while i >= low + 1 {
    acc = acc + a[i]
    i = i - 1
  }
  acc
}

fn shrunk(a : Array[Int]) -> Int {
  let n = a.length()
  let mut i = n - 1
  let _ = a.pop()
  let mut acc = 0
  while i >= 0 {
    acc = acc + a[i]
    i = i - 1
  }
  acc
}

fn slow_ok(a : FixedArray[Int], start : Int) -> Int {
  let mut i = start
  let mut acc = 0
  while i >= -1 {
    acc = acc + a[i]
    if i == 0 { break }
    i = i - 1
  }
  acc
}

pub fn main(world : World) -> Int {
  let args = args_get(world)
  let mode = if args.length() > 1 { args[1] } else { "ok" }
  if mode == "ok" {
    let f0 : FixedArray[Int] = []
    let f1 : FixedArray[Int] = [42]
    let f4 : FixedArray[Int] = [10, 20, 30, 40]
    let out =
      static_ge(f0).to_string() + "," +
      static_ge(f1).to_string() + "," +
      static_ge(f4).to_string() + "," +
      slow_ok(f4, 3).to_string()
    io_println(world, out)
  } else if mode == "cond_k_underflow" {
    let one : FixedArray[Int] = [7]
    io_println(world, cond_k_underflow(one, 0, -5).to_string())
  } else if mode == "entry_wrap" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, entry_wrap(a, -2147483648).to_string())
  } else if mode == "upper_oob" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, range_ver(a, a.length(), 0).to_string())
  } else if mode == "lower_oob" {
    let a : FixedArray[Int] = [1, 2, 3]
    io_println(world, range_ver(a, a.length() - 1, -1).to_string())
  } else if mode == "rhs_adj_wrap" {
    let a : FixedArray[Int] = [1, 2, 3, 4]
    io_println(world, rhs_adj_wrap(a, -2147483648, 2147483647).to_string())
  } else if mode == "shrunk" {
    let a : Array[Int] = [10, 20, 30]
    io_println(world, shrunk(a).to_string())
  } else {
    fail_unknown(world, mode)
  }
  0
}

fn fail_unknown(world : World, mode : String) -> Unit {
  let _ = world
  panic("unknown mode: " + mode)
}
EOF

PION_KEEP_NATIVE_SSA=1 "$PIONC" build --release --emit-ssa "$TMP_DIR/app.ssa" -o "$TMP_DIR/app_rel" "$TMP_DIR/app.pion"

# --- 1. positive + slow-path normal return ----------------------------------------
WANT="0,42,1221100,100"
OUT="$("$TMP_DIR/app_rel" ok)"
[ "$OUT" = "$WANT" ] || fail "ok printed '$OUT', want '$WANT'"
echo "1. ok (static empty/singleton/multi + slow_ok early break) = $OUT -> OK"

# --- 2. exact OOB / wrap / shrunk subprocess checks -------------------------------
check_oob() {
  case_name="$1"
  idx="$2"
  len="$3"
  set +e
  err="$("$TMP_DIR/app_rel" "$case_name" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] || ! printf '%s' "$err" | grep -qF "index ${idx} out of bounds (len ${len})"; then
    fail "case $case_name: rc=$rc output='$err' (want non-zero and 'index ${idx} out of bounds (len ${len})')"
  fi
  echo "   - $case_name: rc=$rc '$err'"
}

check_oob cond_k_underflow -2147483647 1
check_oob entry_wrap -2147483648 3
check_oob upper_oob 3 3
check_oob lower_oob -1 3
check_oob rhs_adj_wrap -2147483648 4
check_oob shrunk 2 2
echo "2. 6 slow-path / wrap / shrunk OOB cases panicked with exact index and len -> OK"

# --- 3. --release SSA -------------------------------------------------------------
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

sg = body("static_ge")
if "@wh_fast_" not in sg or "@wh_slow_" in sg or "@wh_vchk_" in sg or "$pion_panic_oob" in sg:
    sys.exit("FAIL: static_ge must be static_proven zero-OOB:\n%s" % sg)

ver = ["cond_k_underflow", "entry_wrap", "range_ver", "rhs_adj_wrap", "shrunk", "slow_ok"]
for k in ver:
    b = body(k)
    m_f = re.search(r"^@wh_fast_", b, re.M)
    m_s = re.search(r"^@wh_slow_", b, re.M)
    if "@wh_vchk_" not in b or not m_f or not m_s or "$pion_panic_oob" not in b:
        sys.exit("FAIL: %s must emit @wh_vchk_ + @wh_fast_ + @wh_slow_ with OOB fallback:\n%s" % (k, b))
    fast = b[m_f.start():m_s.start()]
    if "_oob" in fast or "$pion_panic_oob" in fast:
        sys.exit("FAIL: %s fast loop keeps OOB check:\n%s" % (k, fast))

if "-2147483648" not in body("cond_k_underflow"):
    sys.exit("FAIL: cond_k_underflow missing INT32_MIN underflow guard")
if "2147483647" not in body("rhs_adj_wrap"):
    sys.exit("FAIL: rhs_adj_wrap missing INT32_MAX rhs_adj guard")
print("3. --release SSA: static_ge static_proven; %d guarded kernels emit @wh_vchk_/@wh_slow_ with check-free fast loops -> OK" % len(ver))
PY

# --- 4. wasm32 --release Node execution & OOB trap checks -------------------------
if command -v node >/dev/null 2>&1; then
  WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/app_rel.wasm" "$TMP_DIR/app.pion"
  WASM_BATCH_TSV="$TMP_DIR/wasm_batch_1.tsv"
  : > "$WASM_BATCH_TSV"
  printf 'ok\t%s\t%s\t\t\n' "$TMP_DIR/app_rel.wasm" "$WANT" >> "$WASM_BATCH_TSV"
  check_wasm_oob() {
    case_name="$1"
    idx="$2"
    len="$3"
    bin="$4"
    printf 'oob\t%s\t%s\t%s\t%s\n' "$bin" "$case_name" "$idx" "$len" >> "$WASM_BATCH_TSV"
  }
  flush_wasm_batch() {
    python3 -S - "$WASM_RT" "$WASM_BATCH_TSV" <<'PYEOF'
import json, subprocess, sys
rt, tsv = sys.argv[1], sys.argv[2]
rows = [line.rstrip("\n").split("\t") for line in open(tsv, encoding="utf-8") if line.strip()]
tok = "DOWNWARD_BCE_WASM"
stdin = "".join(
    json.dumps({"wasm": bin_p, "args": ["ok" if kind == "ok" else case_or_want]}) + "\n"
    for kind, bin_p, case_or_want, _, _ in rows
)
r = subprocess.run(["node", rt, "--pion-run-batch", tok], input=stdin, capture_output=True, text=True)
assert r.returncode == 0, f"wasm32 batch failed rc={r.returncode}: {r.stderr}"
receipts = {}
for line in r.stdout.splitlines():
    parts = line.split("\t", 3)
    if len(parts) == 4 and parts[0] == tok:
        receipts[int(parts[1])] = (int(parts[2]), parts[3])
assert len(receipts) == len(rows), (len(receipts), len(rows))
for i, (kind, bin_p, case_or_want, idx, length) in enumerate(rows):
    rc, chunks_s = receipts[i]
    out_b = bytearray()
    err_lines = []
    if chunks_s:
        for ch in chunks_s.split(","):
            if ch.startswith("o"):
                out_b.extend(bytes.fromhex(ch[1:]))
            elif ch.startswith("e"):
                err_lines.append(bytes.fromhex(ch[1:]).decode("utf-8", "replace"))
    if kind == "ok":
        wout = bytes(out_b).decode("utf-8", "replace").rstrip("\r\n")
        assert rc == 0 and wout == case_or_want, f"FAIL: wasm32 ok printed '{wout}', want '{case_or_want}' (rc={rc} err={err_lines})"
    else:
        want_msg = f"index out of bounds: idx={idx}, len={length}"
        err = "\n".join(err_lines)
        if rc == 0 or want_msg not in err:
            sys.exit(f"FAIL: wasm32 case {case_or_want}: rc={rc} output='{err}' (want non-zero and '{want_msg}')")
PYEOF
    : > "$WASM_BATCH_TSV"
  }
  check_wasm_oob cond_k_underflow -2147483647 1 "$TMP_DIR/app_rel.wasm"
  check_wasm_oob entry_wrap -2147483648 3 "$TMP_DIR/app_rel.wasm"
  check_wasm_oob upper_oob 3 3 "$TMP_DIR/app_rel.wasm"
  check_wasm_oob lower_oob -1 3 "$TMP_DIR/app_rel.wasm"
  check_wasm_oob rhs_adj_wrap -2147483648 4 "$TMP_DIR/app_rel.wasm"
  check_wasm_oob shrunk 2 2 "$TMP_DIR/app_rel.wasm"
  flush_wasm_batch

  cat > "$TMP_DIR/wasm_containers.pion" <<'EOF'
val struct Pair {
  x : Int
  y : Int
}
fn up_arr(a : Array[Int]) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < a.length() { acc = acc + a[i]; i = i + 1 }
  acc
}
fn up_imm(a : ImmArray[Int]) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < a.length() { acc = acc + a[i]; i = i + 1 }
  acc
}
fn flat_rw(a : Array[Pair]) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < a.length() {
    let p = a[i]
    acc = acc + p.x + p.y
    a[i] = Pair::{ x: p.x + 1, y: p.y + 2 }
    i = i + 1
  }
  acc
}
fn flat_oob(a : Array[Pair], n : Int) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < n { acc = acc + a[i].x; i = i + 1 }
  acc
}
fn bytes_xor(b : Bytes, k : Byte) -> Int {
  let mut i = 0
  while i < b.length() { b[i] = b[i] ^ k; i = i + 1 }
  b.length()
}
fn bytes_set_oob(b : Bytes, n : Int) -> Unit {
  let mut i = 0
  while i < n { b[i] = b'\x01'; i = i + 1 }
}
fn imm_bytes_sum(b : ImmBytes) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < b.length() { acc = acc + b[i].to_int(); i = i + 1 }
  acc
}
fn str_sum(s : String, n : Int) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < n { acc = acc + s.code_unit_at(i); i = i + 1 }
  acc
}
fn sv_sum(v : StrView, n : Int) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < n { acc = acc + v.code_unit_at(i); i = i + 1 }
  acc
}
fn bv_sum(v : BytesView, n : Int) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < n { acc = acc + v[i].to_int(); i = i + 1 }
  acc
}
fn ibv_sum(v : ImmBytesView) -> Int {
  let mut i = 0
  let mut acc = 0
  while i < v.length() { acc = acc + v[i].to_int(); i = i + 1 }
  acc
}
fn rd32(b : Bytes, n : Int) -> UInt {
  let mut i = 0
  let mut acc : UInt = 0U
  while i < n { acc = acc + b.read_u32_le(i); i = i + 4 }
  acc
}
fn rd64(b : Bytes, n : Int) -> UInt64 {
  let mut i = 0
  let mut acc : UInt64 = 0UL
  while i < n { acc = acc + b.read_u64_le(i); i = i + 8 }
  acc
}
fn nested_two(a : Array[Int], reps : Int) -> Int {
  let mut r = 0
  let mut acc = 0
  while r < reps {
    let mut i = 0
    while i < a.length() { acc = acc + a[i]; i = i + 1 }
    let mut j = a.length() - 1
    while j >= 0 { acc = acc ^ (a[j] + r); j = j - 1 }
    r = r + 1
  }
  acc
}
pub fn main(world : World) -> Int {
  let args = args_get(world)
  let mode = if args.length() > 1 { args[1] } else { "ok" }
  if mode == "ok" {
    let a : Array[Int] = [1, 2, 3, 4, 5]
    let ia : ImmArray[Int] = [3, 6, 9]
    let ps : Array[Pair] = [Pair::{ x: 1, y: 2 }, Pair::{ x: 3, y: 4 }]
    let b = Bytes::new(16)
    let _ = bytes_xor(b, b'\x5a')
    let ib = b.to_imm()
    let s = "hello world"
    let out = up_arr(a) + up_imm(ia) + flat_rw(ps) + flat_rw(ps) + imm_bytes_sum(ib)
      + str_sum(s, s.length()) + sv_sum(s.view(2, 9), 7) + bv_sum(b.view(1, 10), 9)
      + ibv_sum(ib.view(2, 12)) + rd32(b, 12).to_int() + rd64(b, 8).to_int()
      + nested_two(a, 3)
    io_println(world, out.to_string())
  } else if mode == "bytes_set_oob" {
    let b = Bytes::new(4)
    bytes_set_oob(b, 5)
  } else if mode == "str_oob" {
    io_println(world, str_sum("abc", 4).to_string())
  } else if mode == "flat_oob" {
    let a : Array[Pair] = [Pair::{ x: 1, y: 2 }]
    io_println(world, flat_oob(a, 2).to_string())
  } else if mode == "strview_oob" {
    let s = "abcdef"
    io_println(world, sv_sum(s.view(1, 3), 3).to_string())
  } else if mode == "bytesview_oob" {
    let b = Bytes::new(6)
    io_println(world, bv_sum(b.view(1, 3), 3).to_string())
  } else if mode == "bytes_read_u32_oob" {
    let b = Bytes::new(6)
    io_println(world, rd32(b, 8).to_string())
  } else if mode == "bytes_read_u64_oob" {
    let b = Bytes::new(10)
    io_println(world, rd64(b, 12).to_string())
  } else {
    panic("unknown mode: " + mode)
  }
  0
}
EOF
  "$PIONC" build --release -o "$TMP_DIR/wc_nat" "$TMP_DIR/wasm_containers.pion"
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/wc_rel.wasm" "$TMP_DIR/wasm_containers.pion"
  NAT_WC="$("$TMP_DIR/wc_nat" ok)"
  printf 'ok\t%s\t%s\t\t\n' "$TMP_DIR/wc_rel.wasm" "$NAT_WC" >> "$WASM_BATCH_TSV"
  check_wasm_oob bytes_set_oob 4 4 "$TMP_DIR/wc_rel.wasm"
  check_wasm_oob str_oob 3 3 "$TMP_DIR/wc_rel.wasm"
  check_wasm_oob flat_oob 1 1 "$TMP_DIR/wc_rel.wasm"
  check_wasm_oob strview_oob 2 2 "$TMP_DIR/wc_rel.wasm"
  check_wasm_oob bytesview_oob 2 2 "$TMP_DIR/wc_rel.wasm"
  check_wasm_oob bytes_read_u32_oob 4 6 "$TMP_DIR/wc_rel.wasm"
  check_wasm_oob bytes_read_u64_oob 8 10 "$TMP_DIR/wc_rel.wasm"
  flush_wasm_batch
  echo "4. wasm32 --release Node parity & 13 OOB/wrap/shrunk trap cases -> OK"

  cat > "$TMP_DIR/wasm_static_lut.pion" <<'EOF'
let k_u32 : ImmArray[UInt] = [0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U]
let k_i32 : ImmArray[Int] = [11, 22, 33, 44]
let k_b : ImmArray[Byte] = [b'\x01', b'\x02', b'\x03', b'\x04']
let k_i64 : ImmArray[Int64] = [100L, -200L]
let k_str : ImmArray[String] = ["alpha", "beta"]
let k_raw : ImmBytes = ImmBytes::from_string("01234567")
let k_raw3 : ImmBytes = ImmBytes::from_string("abc")
let k_ascii : String = "Pion"
let k_utf : String = "é猫"
fn static_ok(x : Int, bs : Bytes) -> Int {
  let m = x & 3
  let b0 = bs[0].to_int() & 3
  let u = k_u32[m] ^ k_u32[0] ^ k_u32[3]
  let s = k_i32[m] + k_i32[0] + k_i32[3] + k_b[b0].to_int() + k_b[0].to_int() + k_b[3].to_int()
  let w = k_raw.read_u32_le(x & 4).to_int() + k_raw.read_u32_le(0).to_int() + k_raw.read_u32_le(4).to_int()
  let t = k_ascii.code_unit_at(0) + k_ascii.code_unit_at(x & 3) + k_utf.code_unit_at(0) + k_utf.code_unit_at(4)
  u.to_int() ^ s ^ w ^ t ^ k_i64[x & 1].to_int() ^ k_str[x & 1].length()
}
fn static_mut_neg(s : String) -> Int {
  let mut b = s.code_unit_at(0)
  b = -1
  k_i32[b]
}
pub fn main(world : World) -> Int {
  let args = args_get(world)
  let mode = if args.length() > 1 { args[1] } else { "ok" }
  if mode == "ok" {
    let bs = Bytes::new(4)
    bs[0] = b'\xfe'
    let out = static_ok(-1, bs) + static_ok(2, bs) + k_raw[7].to_int() + k_raw[0].to_int()
    io_println(world, out.to_string() + ":" + k_str[0] + ":" + k_str[1])
  } else if mode == "dyn_neg" {
    let i = if args.length() > 2 { args[2].to_int().unwrap_or(0) } else { -1 }
    io_println(world, k_u32[i].to_string())
  } else if mode == "dyn_len" {
    let i = if args.length() > 2 { args[2].to_int().unwrap_or(0) } else { 4 }
    io_println(world, k_i32[i].to_string())
  } else if mode == "lit_neg" {
    io_println(world, k_i32[-1].to_string())
  } else if mode == "lit_len" {
    io_println(world, k_b[4].to_int().to_string())
  } else if mode == "str_lit_oob" {
    io_println(world, k_str[2])
  } else if mode == "i64_mask_oob" {
    let x = if args.length() > 2 { args[2].to_int().unwrap_or(0) } else { 4 }
    io_println(world, k_i32[x & 2147483647].to_string())
  } else if mode == "bytes_w4_oob" {
    io_println(world, k_raw.read_u32_le(5).to_string())
  } else if mode == "bytes_w4_neg" {
    io_println(world, k_raw.read_u32_le(-1).to_string())
  } else if mode == "bytes3_w4_oob" {
    io_println(world, k_raw3.read_u32_le(0).to_string())
  } else if mode == "mut_neg" {
    io_println(world, static_mut_neg("a").to_string())
  } else {
    panic("unknown mode: " + mode)
  }
  0
}
EOF
  "$PIONC" build --release -o "$TMP_DIR/wsl_nat" "$TMP_DIR/wasm_static_lut.pion"
  "$PIONC" build --release --no-provenance --target wasm32 --emit-ssa "$TMP_DIR/wsl_rel.ssa" -o "$TMP_DIR/wsl_rel.wasm" "$TMP_DIR/wasm_static_lut.pion"
  WSL_FN="$(awk '/fn_static_ok\(/{p=1} p{print} p && /^}/{exit}' "$TMP_DIR/wsl_rel.ssa")"
  [ -n "$WSL_FN" ] || { echo "FAIL: missing fn_static_ok in wasm_static_lut.ssa" >&2; exit 1; }
  printf '%s\n' "$WSL_FN" | grep -Eq 'w_arr_get|w_arr_ep|arr_oob|br4_oob|str_oob|\$pion_const_' && {
    echo "FAIL: wasm32 static_ok kept helper/oob/const load:" >&2
    printf '%s\n' "$WSL_FN" >&2
    exit 1
  }
  [ "$(printf '%s\n' "$WSL_FN" | grep -c 'call \$pion_panic_oob')" = "1" ] || {
    echo "FAIL: wasm32 static_ok expected only bs[0] panic_oob:" >&2
    printf '%s\n' "$WSL_FN" >&2
    exit 1
  }
  NAT_WSL="$("$TMP_DIR/wsl_nat" ok)"
  printf 'ok\t%s\t%s\t\t\n' "$TMP_DIR/wsl_rel.wasm" "$NAT_WSL" >> "$WASM_BATCH_TSV"
  check_wasm_oob dyn_neg -1 4 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob dyn_len 4 4 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob lit_neg -1 4 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob lit_len 4 4 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob str_lit_oob 2 2 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob i64_mask_oob 4 4 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob bytes_w4_oob 5 8 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob bytes_w4_neg -1 8 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob bytes3_w4_oob 0 3 "$TMP_DIR/wsl_rel.wasm"
  check_wasm_oob mut_neg -1 4 "$TMP_DIR/wsl_rel.wasm"
  flush_wasm_batch
  echo "5. wasm32 --release static_hdrs BCE SSA & 10 OOB/width/neg trap cases -> OK"

  mkdir -p "$TMP_DIR/emb_pkg/src"
  python3 -S - "$TMP_DIR/emb_pkg/src" <<'PY'
import os, sys
d = sys.argv[1]
open(os.path.join(d, "b4095.bin"), "wb").write(b"\x11" * 4094 + b"\xab")
open(os.path.join(d, "b4096.bin"), "wb").write(b"\x22" * 4095 + b"\xcd")
PY
  cat > "$TMP_DIR/emb_pkg/pion.toml" <<'EOF'
[package]
name = "emb_bce"
version = "0.1.0"
EOF
  cat > "$TMP_DIR/emb_pkg/src/main.pion" <<'EOF'
let B4095 : ImmBytes = include_bytes("b4095.bin")
let B4096 : ImmBytes = include_bytes("b4096.bin")
fn read4095() -> Int { B4095[4094].to_int() }
pub fn main(world : World) -> Int {
  io_println(world, read4095().to_string() + ":" + B4096[4095].to_int().to_string())
  0
}
EOF
  "$PIONC" build --release --no-provenance --target wasm32 --emit-ssa "$TMP_DIR/emb_inline.ssa" -o "$TMP_DIR/emb_inline.wasm" "$TMP_DIR/emb_pkg"
  R4095_FN="$(awk '/fn_read4095\(/{p=1} p{print} p && /^}/{exit}' "$TMP_DIR/emb_inline.ssa")"
  [ -n "$R4095_FN" ] || { echo "FAIL: missing fn_read4095 in emb_inline.ssa" >&2; exit 1; }
  printf '%s\n' "$R4095_FN" | grep -Eq 'w_arr_get|w_arr_ep|arr_oob|bytes_oob|br4_oob|pion_panic_oob|\$pion_const_' && {
    echo "FAIL: wasm32 read4095 kept helper/oob/const load:" >&2
    printf '%s\n' "$R4095_FN" >&2
    exit 1
  }
  "$PIONC" build --release --no-provenance --target wasm32 -o "$TMP_DIR/emb_blob.wasm" "$TMP_DIR/emb_pkg"
  [ "$(wc -c < "$TMP_DIR/emb_blob.wasm")" -ge 4096 ] || { echo "FAIL: emb_blob.wasm missing 4096B blob" >&2; exit 1; }
  printf 'ok\t%s\t%s\t\t\n' "$TMP_DIR/emb_blob.wasm" "171:205" >> "$WASM_BATCH_TSV"
  flush_wasm_batch
  echo "6. wasm32 --release include_bytes 4095B inline BCE & 4096B blob pure-static-index -> OK"
fi
echo "=== downward_bce: ALL PASSED ==="
