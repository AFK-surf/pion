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
python3 -E - "$TMP_DIR/app.ssa" <<'PY'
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
echo "=== downward_bce: ALL PASSED ==="
