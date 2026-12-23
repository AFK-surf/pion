#!/bin/sh
# P114: QBE loop jump-table private spill-home store sinking
# (vendor/qbe/rega.c `sinktablehomes` / `sinkhome`;
#  Lean: tests/lean/proofs/QbeJtblEdgeSpill.lean).
# After register allocation, the shadow store of a single-definition integer
# temporary into its private spill home, in a loop jump-table block or its
# unique predecessor, becomes a `nop` and is prepended (from the register
# still holding the value after the dispatch) to the table targets that can
# read the home: only when they are at most half of the entries, each has the
# table as sole predecessor, and nothing reads the home after the original
# store. `-d R` reports `sunk homes: N` per function.
# Verifies:
#   1. p114.pion (register-hungry `match` interpreter: calls on a minority of
#      opcodes, gap / negative / out-of-range opcodes on the default entries,
#      early `break`, jumps, 0..5000 rounds): output equals ref.py exactly for
#      Native dev & --release, Wasm32 dev & --release and ASan dev & --release;
#      the native SSA of `run_vm` sinks at least one home.
#   2. gen_cfg.py fixture: `qbe -d SR` structure (check_dump.py) for
#      amd64_sysv, arm64_apple and arm64 (moved stores, sole-predecessor
#      targets, hot entries without the store, kept homes for majority /
#      late-read / multi-predecessor cases, one store on a target shared by
#      duplicate entries, register = end-of-table map); mutate_dump.py checks
#      that the checker rejects tampered dumps; C reference differential of
#      13 functions x 10244 inputs through `qbe --obj` and text assembly on
#      the host (x86-64 ELF or AArch64 Mach-O), every function counted.
#   3. benchmarks/v2/pion/bytecode_vm.pion: dev and --release print the same
#      line as the C version; `run_vm` sinks at least one dispatch home.
#   4. An ASan + UBSan QBE (when the compiler can build one) replays every
#      QBE input of this test with halt_on_error.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p114_qbe_jtbl_edge_spill"
SRC="$DIR/p114.pion"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
FIX_DIR=$(mktemp -d)
trap 'rm -rf "$FIX_DIR"' EXIT
TMP_DIR="$FIX_DIR"
export PION_CACHE_DIR="$FIX_DIR/cas"
mkdir -p "$PION_CACHE_DIR" "$FIX_DIR/ssa" "$FIX_DIR/sanq"

if [ ! -x "$QBE" ]; then
  echo "FAIL: QBE binary not found at $QBE" >&2
  exit 1
fi

HOST_S="$(uname -s)"
HOST_M="$(uname -m)"
HOST_CHECKS=1
DUMP_TARGETS="amd64_sysv arm64_apple arm64"
case "$HOST_S/$HOST_M" in
  Darwin/arm64|Darwin/aarch64)
    if [ "${PION_OFFLOAD_ONLY:-0}" = 1 ]; then
      HOST_CHECKS=0
      DUMP_TARGETS="amd64_sysv arm64"
    elif [ "${PION_P114_ALL:-0}" != 1 ]; then
      DUMP_TARGETS=arm64_apple
    fi ;;
esac

check() { # $1 label, $2 output file
  if ! diff -u "$FIX_DIR/expected.txt" "$2" >&2; then
    echo "FAIL: p114 $1" >&2
    exit 1
  fi
  echo "p114 $1 ok"
}

# sunk FILE FUNCTION-REGEX -> the `sunk homes` count of that function in a
# `qbe -d R` dump (fails when the function or the statistic is missing).
sunk() {
  python3 -S -E - "$1" "$2" <<'PYEOF'
import re, sys
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(newline="\n")
text = open(sys.argv[1]).read()
parts = re.split(r'\*\*\*\* Function (\S+) \*\*\*\*', text)
hits = [(n, s) for n, s in zip(parts[1::2], parts[2::2]) if re.fullmatch(sys.argv[2], n)]
if len(hits) != 1:
    raise SystemExit(f"FAIL: p114 want one function matching {sys.argv[2]}, got {[n for n, _ in hits]}")
m = re.search(r'sunk homes: (\d+)', hits[0][1])
if m is None:
    raise SystemExit(f"FAIL: p114 no `sunk homes` statistic for {hits[0][0]}")
print(m.group(1))
PYEOF
}

# Probe sanitizer toolchains and reuse prebuilt archives via san-rt.sh (keeps .cc ABI check).
ASAN=0
ASAN_RUN_OPTS=""
ASAN_RT=""
if [ "$HOST_CHECKS" = 1 ]; then
  if printf 'int main(void){return 0;}\n' | "$CC_BIN" -x c - -fsanitize=address -o "$FIX_DIR/asan_probe" 2>/dev/null \
    && "$FIX_DIR/asan_probe"; then
    ASAN=1
  elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
    echo "FAIL: p114 needs ASan (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one" >&2
    exit 1
  else
    echo "NOTE: $CC_BIN -fsanitize=address unavailable; skipping p114 ASan checks"
  fi
  # LeakSanitizer is not available everywhere (e.g. Apple Clang on macOS ARM64).
  if [ "$ASAN" = 1 ] && (ASAN_OPTIONS=detect_leaks=1 "$FIX_DIR/asan_probe") >/dev/null 2>&1; then
    ASAN_RUN_OPTS="detect_leaks=1"
  fi
  if [ "$ASAN" = 1 ]; then
    echo "p114 ASan options: ${ASAN_RUN_OPTS:-<none, no LeakSanitizer>}"
    PRE_ASAN="${PION_ASAN_RT_LIB:-${PION_RT_ASAN_LIB:-}}"
    PION_ASAN_RT_LIB="$PRE_ASAN" CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$FIX_DIR/libpionrt_asan.a"
    ASAN_RT="$FIX_DIR/libpionrt_asan.a"
  fi
fi

p114_step4_fixture() {
  # 4. QBE fixture: -d SR structure on three targets, differential on the host.
  mkdir -p "$TMP_DIR/cfg"
  python3 -S -E "$DIR/gen_cfg.py" "$TMP_DIR/cfg"
  cp "$TMP_DIR/cfg/cfg.ssa" "$FIX_DIR/ssa/cfg.ssa"
  for T in $DUMP_TARGETS; do
    "$QBE" -t "$T" -d SR -o /dev/null "$TMP_DIR/cfg/cfg.ssa" 2> "$TMP_DIR/cfg/sr_$T.txt"
    python3 -S -E "$DIR/check_dump.py" "$TMP_DIR/cfg/sr_$T.txt" "$TMP_DIR/cfg/expect.txt" "$T"
  done
  # Only the fixed amd64_sysv dump feeds the five checker mutations.
  if [ "$DUMP_TARGETS" != arm64_apple ]; then
    python3 -S -E "$DIR/mutate_dump.py" "$TMP_DIR/cfg/sr_amd64_sysv.txt" "$TMP_DIR/cfg/expect.txt" "$DIR/check_dump.py" "$TMP_DIR/cfg"
  fi
  if [ "$HOST_CHECKS" = 0 ]; then
    return 0
  fi
  "$CC_BIN" -O1 -c "$TMP_DIR/cfg/check.c" -o "$TMP_DIR/cfg/check.o"
  fixture_run() { # $1 label, $2 object or assembly file
    "$CC_BIN" -O1 "$TMP_DIR/cfg/check.o" "$2" -o "$TMP_DIR/cfg/check_$1"
    "$TMP_DIR/cfg/check_$1" > "$TMP_DIR/cfg/$1.out"
    # Every function exactly once with all 10244 inputs, then `total N bad 0`.
    python3 -S -E - "$TMP_DIR/cfg/expect.txt" "$TMP_DIR/cfg/$1.out" "$1" <<'PYEOF'
import re, sys
def need(ok, msg):
    if not ok:
        raise SystemExit(f"FAIL: p114 fixture {sys.argv[3]}: {msg}")
# Anchored here as well, so a shrunken expect.txt cannot pass unnoticed.
NAMES = ['sink7', 'sink11', 'sink14', 'sink18', 'sink23', 'pred14', 'dup14', 'dup23',
         'major23', 'head23', 'multi14', 'multi23', 'flat14']
names = [ln.split()[0] for ln in open(sys.argv[1]).read().split('\n') if ln.strip()]
need(names == NAMES, f"expect.txt lists {names}, want {NAMES}")
lines = open(sys.argv[2]).read().split('\n')
need(lines[-1] == '', "output does not end with a newline")
lines = lines[:-1]
need(len(lines) == len(names) + 1, f"{len(lines)} lines, want {len(names) + 1}: {lines}")
seen = []
for ln in lines[:-1]:
    m = re.fullmatch(r'(\w+) (\d+) ([0-9a-f]{8})', ln)
    need(m is not None, f"unexpected line {ln!r}")
    need(int(m.group(2)) == 10244, f"{m.group(1)} ran {m.group(2)} inputs, want 10244")
    seen.append(m.group(1))
need(seen == names, f"functions {seen} != {names}")
want = 10244 * len(NAMES)
need(want == 133172 and lines[-1] == "total 133172 bad 0", f"last line {lines[-1]!r}, want 'total 133172 bad 0'")
print(f"p114 fixture {sys.argv[3]}: {len(NAMES)} functions x 10244 = {want} inputs equal the C reference")
PYEOF
  }
  "$QBE" -o "$TMP_DIR/cfg/cfg.s" "$TMP_DIR/cfg/cfg.ssa"
  fixture_run text "$TMP_DIR/cfg/cfg.s"
  OBJ=0
  case "$HOST_S/$HOST_M" in
    Linux/x86_64|Linux/amd64|Darwin/arm64|Darwin/aarch64) OBJ=1 ;;
  esac
  if [ "$OBJ" = 1 ]; then
    "$QBE" --obj -o "$TMP_DIR/cfg/cfg.o" "$TMP_DIR/cfg/cfg.ssa"
    fixture_run obj "$TMP_DIR/cfg/cfg.o"
    if ! diff -u "$TMP_DIR/cfg/text.out" "$TMP_DIR/cfg/obj.out" >&2; then
      echo "FAIL: p114 fixture --obj and text assembly disagree" >&2
      exit 1
    fi
  else
    echo "NOTE: no direct object route on $HOST_S/$HOST_M; text assembly only"
  fi
}

if [ "$HOST_CHECKS" = 0 ]; then
  p114_step4_fixture
  echo "PASS: p114_qbe_jtbl_edge_spill (non-Apple dumps)"
  exit 0
fi

python3 -S -E "$DIR/ref.py" > "$FIX_DIR/expected.txt"
LINES=$(wc -l < "$FIX_DIR/expected.txt" | tr -d ' ')
if [ "$LINES" -ne 36 ]; then
  echo "FAIL: p114 reference has $LINES lines, want 36" >&2
  exit 1
fi

p114_half_a() {
  # 1. Native dev / --release: exact output and a sunk home in run_vm.
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --emit-ssa "$FIX_DIR/ssa/$MODE.ssa" -o "$TMP_DIR/p114_$MODE" "$SRC"
    "$TMP_DIR/p114_$MODE" > "$TMP_DIR/$MODE.out"
    check "native $MODE" "$TMP_DIR/$MODE.out"
    JT=$(grep -c '^[[:space:]]*jtbl ' "$FIX_DIR/ssa/$MODE.ssa") || {
      echo "FAIL: p114 $MODE SSA has no jtbl (or is unreadable)" >&2
      exit 1
    }
    "$QBE" -d R -o /dev/null "$FIX_DIR/ssa/$MODE.ssa" 2> "$TMP_DIR/$MODE.rega"
    N=$(sunk "$TMP_DIR/$MODE.rega" '\S*run_vm\S*' | tr -d '\r')
    if [ "$N" -lt 1 ]; then
      echo "FAIL: p114 $MODE run_vm sinks no spill home" >&2
      exit 1
    fi
    echo "p114 native $MODE: $JT jtbl, run_vm sunk homes: $N"
  done

  # 3. ASan (dev & --release), reusing Step 1's warm CAS in the same half.
  if [ "$ASAN" = 1 ]; then
    for MODE in "" --release; do
      "$PIONC" build $MODE --emit-obj "$TMP_DIR/p114.o" "$SRC"
      "$CC_BIN" -fsanitize=address "$TMP_DIR/p114.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p114_asan"
      ASAN_OPTIONS="$ASAN_RUN_OPTS" "$TMP_DIR/p114_asan" > "$TMP_DIR/asan.out"
      check "ASan ${MODE:-dev}" "$TMP_DIR/asan.out"
    done
  fi

  # 5. bytecode_vm: dev == release == C, and run_vm sinks dispatch homes.
  VM="$ROOT_DIR/benchmarks/v2/pion/bytecode_vm.pion"
  "$CC_BIN" -O2 -o "$TMP_DIR/vm_c" "$ROOT_DIR/benchmarks/v2/c/bytecode_vm.c" -lm
  "$TMP_DIR/vm_c" > "$TMP_DIR/vm_c.out"
  if [ ! -s "$TMP_DIR/vm_c.out" ]; then
    echo "FAIL: p114 C bytecode_vm printed nothing" >&2
    exit 1
  fi
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --emit-ssa "$FIX_DIR/ssa/vm_$MODE.ssa" -o "$TMP_DIR/vm_$MODE" "$VM"
    "$TMP_DIR/vm_$MODE" > "$TMP_DIR/vm_$MODE.out"
    if ! diff -u "$TMP_DIR/vm_c.out" "$TMP_DIR/vm_$MODE.out" >&2; then
      echo "FAIL: p114 bytecode_vm $MODE output differs from C" >&2
      exit 1
    fi
    "$QBE" -d R -o /dev/null "$FIX_DIR/ssa/vm_$MODE.ssa" 2> "$TMP_DIR/vm_$MODE.rega"
    N=$(sunk "$TMP_DIR/vm_$MODE.rega" '\S*run_vm\S*' | tr -d '\r')
    if [ "$N" -lt 1 ]; then
      echo "FAIL: p114 bytecode_vm $MODE run_vm sinks no dispatch home" >&2
      exit 1
    fi
    echo "p114 bytecode_vm $MODE: $(cat "$TMP_DIR/vm_$MODE.out") (= C), run_vm sunk homes: $N"
  done
}

p114_half_b() {
  # 2. Wasm32 dev & --release
  if command -v node >/dev/null 2>&1; then
    for MODE in dev release; do
      FLAG=""
      [ "$MODE" = "release" ] && FLAG="--release"
      "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/$MODE.wasm" "$SRC"
      node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/$MODE.wasm" > "$TMP_DIR/w$MODE.out"
      check "wasm32 $MODE" "$TMP_DIR/w$MODE.out"
    done
  else
    echo "NOTE: node unavailable; skipping p114 Wasm32 checks"
  fi

  p114_step4_fixture
}

e2e_pair p114_half_a p114_half_b

# 6. ASan + UBSan QBE over every QBE input above (bounded parallel).
SAN_QBE=""
if [ "$ASAN" = 1 ] && [ -n "${PION_QBE_SAN:-}" ] && [ -x "$PION_QBE_SAN" ]; then
  SAN_QBE="$PION_QBE_SAN"
elif [ "$ASAN" = 1 ]; then
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/build-qbe-san.sh" "$FIX_DIR/sanq" || SAN_RC=$?
  if [ "$SAN_RC" -eq 0 ]; then
    SAN_QBE="$FIX_DIR/sanq/qbe"
  elif [ "$SAN_RC" -ne 77 ]; then
    echo "FAIL: p114 ASan+UBSan QBE build failed (exit $SAN_RC)" >&2
    exit 1
  fi
fi
if [ -n "$SAN_QBE" ]; then
  ASAN_OPTIONS="${ASAN_RUN_OPTS:+$ASAN_RUN_OPTS:}halt_on_error=1:detect_stack_use_after_return=0:fast_unwind_on_malloc=0:quarantine_size_mb=16" \
  UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1" \
  python3 -S -E - "$SAN_QBE" "$FIX_DIR/sanq" \
    "$FIX_DIR/ssa/dev.ssa" "$FIX_DIR/ssa/release.ssa" "$FIX_DIR/ssa/cfg.ssa" "$FIX_DIR/ssa/vm_dev.ssa" "$FIX_DIR/ssa/vm_release.ssa" <<'PYEOF'
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

san_qbe, out_dir = sys.argv[1:3]
inputs = sys.argv[3:]
tasks = []
idx = 0
for inp in inputs:
    for t in ("amd64_sysv", "arm64_apple"):
        tasks.append((idx, inp, ["-t", t], ".s"))
        idx += 1
        tasks.append((idx, inp, ["-t", t, "--obj"], ".o"))
        idx += 1
jobs = min(os.cpu_count() or 1, 4)

def run_one(item):
    i, inp, opts, ext = item
    r = subprocess.run([san_qbe, *opts, "-o", os.path.join(out_dir, f"out_{i}{ext}"), inp])
    if r.returncode != 0:
        raise SystemExit(f"FAIL: p114 sanitized QBE {' '.join(opts)} {inp}")

with ThreadPoolExecutor(max_workers=jobs) as pool:
    list(pool.map(run_one, tasks))
PYEOF
  echo "p114 ASan+UBSan QBE: 5 inputs x {amd64_sysv, arm64_apple} x {text, --obj} clean"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  echo "FAIL: p114 needs ASan+UBSan (PION_REQUIRE_SANITIZERS=1) but $CC_BIN cannot build one" >&2
  exit 1
else
  echo "NOTE: $CC_BIN -fsanitize=address,undefined unavailable; skipping the sanitized QBE replay"
fi

echo "PASS: p114_qbe_jtbl_edge_spill"
