#!/bin/sh
# QBE `bswap` + one-branch `read_*` bounds check.
#   1. bswap.ssa (w / l, source live after a 2-address amd64 bswap, a w bswap
#      of an l temporary, constant folding, 16 + 16 live values): the text of
#      amd64_sysv / amd64_win has bswapl / bswapq and arm64 / arm64_apple has
#      rev, rv64 lowers it (no bswap / rev8; not run), no byte swap is left in
#      the constant functions. On an amd64 Linux, arm64 Linux or arm64 macOS
#      host, driver.c runs its text-assembly and `--obj` routes against a C
#      reference (same output). `--obj` objects of amd64_sysv ELF, amd64_win
#      COFF, arm64 ELF, arm64_apple Mach-O and arm64_win COFF are encoded
#      exactly (`[REX.W|REX.B] 0F C8+r`, `rev` w / x) wherever the host's
#      objdump can disassemble them (LLVM objdump: all five; GNU objdump: the
#      formats its build supports), and the host's `--obj` byte swaps are the
#      ones of its assembled text.
#   2. be_reads.pion: every `read_*_be` of Bytes, BytesView (a non-zero base
#      and a nested subview) and ImmBytes (203 and 7 bytes) at every in-range
#      offset prints ref.py's line on native dev, --release and Wasm32 (with
#      node); its native SSA has `=w bswap` / `=l bswap`, no shift / mask
#      swap, and one conditional branch per wide bounds check; `--emit-asm`
#      for amd64_sysv / arm64 has bswap / rev.
#   3. The bounds matrix (lengths 0, 1, 3, 7, 8, 16 x offsets -1, -8, -9,
#      INT_MIN, 0, len - w, len - w + 1, len, INT_MAX x widths 2 / 4 / 8 x
#      every read_*_be, Bytes and BytesView): each in-range read reads (step
#      2); each out-of-range read_u16_be / read_u32_be / read_u64_be (one per
#      width: the check does not depend on the signedness) panics with its
#      exact index and length on native dev and --release, and the Bytes ones
#      at lengths 0, 7 and 16 on Wasm32.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/qbe_bswap_bytes"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
HOST="$(uname -s)/$(uname -m)"
fail() { echo "FAIL: $*" >&2; exit 1; }
[ -x "$QBE" ] || fail "QBE binary not found at $QBE"

echo "=== qbe_bswap_bytes: QBE bswap + one-branch read_* bounds check ==="

# --- 1. bswap.ssa -------------------------------------------------------------
SSA="$DIR/bswap.ssa"
# fn_body FILE NAME: the text of one function (label to the next .type/.globl).
fn_body() {
  awk -v n="$2" '
    $0 ~ "^_?" n ":" { on = 1; next }
    on && /^(\.globl|\.type|_?[a-z_0-9]+:$)/ { exit }
    on { print }' "$1"
}
for T in amd64_sysv amd64_win arm64 arm64_apple rv64; do
  "$QBE" -t "$T" -o "$TMP_DIR/$T.s" "$SSA"
  case "$T" in
    amd64*) PAT='bswap' ;;
    arm64*) PAT='[[:space:]]rev[[:space:]]' ;;
    rv64) PAT='rev8\|bswap' ;;
  esac
  N=$(grep -c "$PAT" "$TMP_DIR/$T.s" || true)
  if [ "$T" = rv64 ]; then
    [ "$N" -eq 0 ] || fail "$T: $N byte-swap instructions (want the SWAR lowering)"
  else
    [ "$N" -ge 36 ] || fail "$T: $N byte swaps in the text (want >= 36)"
    case "$T" in
      amd64*) grep -q 'bswapl' "$TMP_DIR/$T.s" && grep -q 'bswapq' "$TMP_DIR/$T.s" || fail "$T: bswapl and bswapq expected" ;;
      arm64*) grep -q 'rev[[:space:]]*w' "$TMP_DIR/$T.s" && grep -q 'rev[[:space:]]*x' "$TMP_DIR/$T.s" || fail "$T: rev w and rev x expected" ;;
    esac
  fi
  for f in bw_const bl_const bl_const_neg; do
    if fn_body "$TMP_DIR/$T.s" "$f" | grep -q "$PAT"; then
      fail "$T: $f keeps a byte swap (constant folding)"
    fi
  done
done
echo "1a. text: amd64_sysv / amd64_win bswapl+bswapq, arm64 / arm64_apple rev w+x, rv64 SWAR, constants folded -> OK"

OBJDUMP=""
for t in llvm-objdump objdump; do
  if command -v "$t" >/dev/null 2>&1; then OBJDUMP="$t"; break; fi
done
HOST_T=""
case "$HOST" in
  Linux/x86_64|Linux/amd64) HOST_T=amd64_sysv ;;
  Linux/aarch64|Linux/arm64) HOST_T=arm64 ;;
  Darwin/arm64) HOST_T=arm64_apple ;;
esac
# Direct objects of every --obj target; encodings checked where objdump reads them.
ENC=0
for T in amd64_sysv amd64_win arm64 arm64_apple arm64_win; do
  "$QBE" -t "$T" --obj -o "$TMP_DIR/$T.o" "$SSA"
  [ -s "$TMP_DIR/$T.o" ] || fail "$T --obj: empty object"
  [ -n "$OBJDUMP" ] || continue
  if "$OBJDUMP" -d "$TMP_DIR/$T.o" > "$TMP_DIR/$T.o.dis" 2>/dev/null && grep -q '^[[:space:]]*[0-9a-f]*:' "$TMP_DIR/$T.o.dis"; then
    case "$T" in amd64*) A=amd64 ;; *) A=arm64 ;; esac
    python3 -SE "$DIR/check_enc.py" "$A" "$TMP_DIR/$T.o.dis"
    ENC=$((ENC + 1))
  fi
done
if [ -n "$HOST_T" ]; then
  REF=""
  for route in text obj; do
    if [ "$route" = text ]; then SRC="$TMP_DIR/$HOST_T.s"; else SRC="$TMP_DIR/$HOST_T.o"; fi
    "$CC_BIN" -O1 -o "$TMP_DIR/drv_$route" "$DIR/driver.c" "$SRC"
    OUT="$("$TMP_DIR/drv_$route")" || fail "$HOST_T $route: $OUT"
    case "$OUT" in "bswap ok "*) ;; *) fail "$HOST_T $route: $OUT" ;; esac
    [ -z "$REF" ] || [ "$OUT" = "$REF" ] || fail "$HOST_T text '$REF' != obj '$OUT'"
    REF="$OUT"
  done
  echo "1b. $HOST_T text assembly and --obj vs C reference: $REF -> OK"
  if [ -n "$OBJDUMP" ]; then
    "$CC_BIN" -c -o "$TMP_DIR/as.o" "$TMP_DIR/$HOST_T.s"
    "$OBJDUMP" -d "$TMP_DIR/as.o" > "$TMP_DIR/as.dis"
    case "$HOST_T" in amd64*) A=amd64 ;; *) A=arm64 ;; esac
    python3 -SE "$DIR/check_enc.py" "$A" "$TMP_DIR/$HOST_T.o.dis" "$TMP_DIR/as.dis"
  fi
fi
echo "1c. --obj encodings checked on $ENC of 5 targets ($OBJDUMP) -> OK"

# --- 2. read_*_be in Pion -----------------------------------------------------
WANT="$(python3 -SE "$DIR/ref.py")"
PION_KEEP_NATIVE_SSA=1 "$PIONC" build -o "$TMP_DIR/be_dev" "$DIR/be_reads.pion"
"$PIONC" build --release -o "$TMP_DIR/be_rel" "$DIR/be_reads.pion"
for b in dev rel; do
  OUT="$("$TMP_DIR/be_$b")"
  [ "$OUT" = "$WANT" ] || fail "native $b printed '$OUT', want '$WANT'"
done
HAVE_NODE=0
if command -v node >/dev/null 2>&1; then
  HAVE_NODE=1
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/be.wasm" "$DIR/be_reads.pion"
  OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/be.wasm")"
  [ "$OUT" = "$WANT" ] || fail "wasm32 printed '$OUT', want '$WANT'"
fi
echo "2a. Bytes / BytesView / subview / ImmBytes read_*_be: native dev, release$( [ $HAVE_NODE = 1 ] && echo ', Wasm32') = ref.py -> OK"

cat "$PION_CACHE_DIR"/ssa/*.ssa > "$TMP_DIR/be.ssa" 2>/dev/null || true
[ -s "$TMP_DIR/be.ssa" ] || fail "no native SSA kept in $PION_CACHE_DIR/ssa"
grep -q '=w bswap ' "$TMP_DIR/be.ssa" || fail "native SSA has no =w bswap"
grep -q '=l bswap ' "$TMP_DIR/be.ssa" || fail "native SSA has no =l bswap"
if grep -q ', 65280$' "$TMP_DIR/be.ssa"; then fail "native SSA keeps the shift / mask byte swap"; fi
python3 -SE - "$TMP_DIR/be.ssa" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
if re.search(r"@b?v?r[248]_chk", s):
    sys.exit("FAIL: a two-branch bounds check (@..._chk) is left")
oob = re.findall(r"^@(bv?r[248]_oob\w*)", s, re.M)
jumps = re.findall(r"jnz [^,]+, @(bv?r[248]_oob\w*), @", s)
if not oob or sorted(oob) != sorted(jumps):
    sys.exit("FAIL: %d wide-read oob labels but %d branches to them" % (len(oob), len(jumps)))
print("2b. native SSA: =w / =l bswap, %d wide bounds checks with one branch each -> OK" % len(oob))
PY
for T in amd64_sysv arm64; do
  "$PIONC" build --release --target "$T" --emit-asm "$TMP_DIR/be_$T.s" "$DIR/be_reads.pion"
  case "$T" in
    amd64*) grep -q 'bswapl' "$TMP_DIR/be_$T.s" && grep -q 'bswapq' "$TMP_DIR/be_$T.s" || fail "$T --emit-asm: no bswapl / bswapq" ;;
    *) grep -q 'rev[[:space:]]*w' "$TMP_DIR/be_$T.s" && grep -q 'rev[[:space:]]*x' "$TMP_DIR/be_$T.s" || fail "$T --emit-asm: no rev w / x" ;;
  esac
done
echo "2c. --emit-asm: amd64_sysv bswapl / bswapq, arm64 rev w / x -> OK"

# --- 3. out-of-range offsets panic exactly --------------------------------------
python3 -SE "$DIR/ref.py" list > "$TMP_DIR/oob.txt"
N="$(python3 -SE - "$TMP_DIR/oob.txt" "$TMP_DIR/be_dev" "$TMP_DIR/be_rel" <<'PY'
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

oob_path, be_dev, be_rel = sys.argv[1:4]
cases = []
with open(oob_path, "r", encoding="utf-8") as f:
    for line in f:
        parts = line.split()
        if not parts:
            continue
        case, idx, length, m, view = parts[0], parts[1], parts[2], parts[3], parts[4]
        if m != "0":
            continue
        cases.append((case, idx, length, view))

try:
    usable = len(os.sched_getaffinity(0))
except AttributeError:
    usable = os.cpu_count() or 1
jobs = min(usable, 4)

def check_one(item):
    case, idx, length, view = item
    needle = f"index {idx} out of bounds (len {length})"
    for label, exe in (("dev", be_dev), ("rel", be_rel)):
        r = subprocess.run([exe, case], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        if r.returncode == 0 or needle not in r.stdout:
            raise SystemExit(f"FAIL: native {label} case {case} (idx {idx}, len {length}, view {view}): rc={r.returncode} {r.stdout}")

with ThreadPoolExecutor(max_workers=jobs) as pool:
    list(pool.map(check_one, cases))

print(len(cases))
PY
)"
[ "$N" -ge 250 ] || fail "only $N out-of-range cases ran"
NW=0
if [ "$HAVE_NODE" = 1 ]; then
  NW="$(node --input-type=module - "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/be.wasm" "$TMP_DIR/oob.txt" <<'JS'
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const [rtPath, wasmPath, oobPath] = process.argv.slice(2);
const { createPionRuntime } = await import(pathToFileURL(rtPath).href);
const wasmBytes = fs.readFileSync(wasmPath);
const mod = new WebAssembly.Module(wasmBytes);

let nw = 0;
for (const line of fs.readFileSync(oobPath, "utf8").split(/\r?\n/)) {
  const parts = line.trim().split(/\s+/);
  if (parts.length < 5) continue;
  const [c, idx, len, m, view] = parts;
  if (m !== "0" || view !== "0") continue;
  if (len !== "0" && len !== "7" && len !== "16") continue;
  let errOut = "";
  const rt = createPionRuntime({
    args: [wasmPath, c],
    wasmBytes,
    fs,
    eprintln: (s) => { errOut += s + "\n"; },
  });
  const inst = new WebAssembly.Instance(mod, rt.imports);
  rt.bindExports(inst.exports);
  const mainFn = inst.exports.main || inst.exports._start || inst.exports.pion_main;
  let threw = false;
  try {
    mainFn(2, 0n);
  } catch (e) {
    threw = true;
    errOut += String(e && e.message ? e.message : e);
  }
  const needle = `idx=${idx}, len=${len}`;
  if (!threw || !errOut.includes(needle)) {
    console.error(`FAIL: wasm32 case ${c} (idx ${idx}, len ${len}): threw=${threw} ${errOut}`);
    process.exit(1);
  }
  nw += 1;
}
console.log(nw);
JS
)"
fi
echo "3. $N out-of-range reads panic with exact index / length on native dev + release, $NW on Wasm32 -> OK"

echo "=== qbe_bswap_bytes: ALL PASSED ==="
