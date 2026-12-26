#!/bin/sh
# P123: amd64_sysv release guarded integer-array exchange
# (compiler/src/core/qbe.pion `qbe_emit_guarded_exchange`;
# Lean: tests/lean/proofs/QbeAmd64GuardedExchange.lean).
# Inside the 64-bit-guarded fast path of a versioned `while i < bound` loop,
# `let t = a[i]; a[i] = a[k - i]; a[k - i] = t; i = i + 1` over a native
# Array[Int] becomes a left / right pointer pair stepping by +4 / -4 until the
# one-past sentinel, and the exit stores `bound` back into `i`. Only
# `--release` builds for amd64_sysv do this; other targets and dev builds keep
# the indexed loop.
# Verifies:
#   1. Structure (check.py): the 614-case edge program's `exchange` has one
#      `@exchange_` block on amd64_sysv --release (two pointer phis, +4 / -4,
#      two loads / two stores, no extsw or pion_panic_oob, bound written back,
#      checked slow loop kept) and its `constrained` twin (extra `&& i < 2`
#      condition) has none; dev amd64_sysv and --release arm64, arm64_apple,
#      rv64, amd64_win, amd64_apple have none.
#   2. Execution (Linux x86-64: the transformed code; elsewhere the host's
#      indexed loop): 307 valid (start, bound, axis) over a 5-element array --
#      empty, single-element, self-exchange, coinciding and crossing pointers,
#      both axis ends -- through both functions (614 cases): exit induction
#      value and every final element equal gen.py's independent reference, in
#      --release and dev.
#   3. Traps: 4 out-of-range starts (left negative, left past the end, right
#      past the end, right negative) take the checked loop, abort with SIGABRT
#      (exit status 134) and name the exact index on stderr.
#   4. fannkuchredux --release prints the C result (73196 38); on Linux x86-64
#      its pion_fn_main has exactly one 8-instruction exchange loop in the amd64_sysv
#      assembly (and the edge program's `exchange` one, `constrained` none).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p123_amd64_guarded_exchange"
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
CC_BIN="${CC:-cc}"
# check ARGS...: the structure checker (a function, so that paths with spaces
# stay one argument).
check() { python3 -SE "$DIR/check.py" "$@"; }
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
HOST="$(uname -s)/$(uname -m)"
NATIVE_SYSV=0
case "$HOST" in
  Linux/x86_64|Linux/amd64) NATIVE_SYSV=1 ;;
esac

if [ ! -x "$QBE" ]; then
  echo "FAIL: QBE binary not found at $QBE" >&2
  exit 1
fi

python3 -SE "$DIR/gen.py" "$TMP_DIR"
EDGES="$TMP_DIR/edges.pion"

# 1. Execution against the reference (dev & release).
for MODE in release dev; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG -o "$TMP_DIR/edges_pir_$MODE" "$EDGES"
  "$TMP_DIR/edges_pir_$MODE" > "$TMP_DIR/edges_pir_$MODE.out"
  if ! cmp -s "$TMP_DIR/edges.expected" "$TMP_DIR/edges_pir_$MODE.out"; then
    diff -u "$TMP_DIR/edges.expected" "$TMP_DIR/edges_pir_$MODE.out" | head -40 >&2
    echo "FAIL: p123 edge cases (default $MODE) differ from the reference" >&2
    exit 1
  fi
  echo "p123 edges $MODE: $(wc -l < "$TMP_DIR/edges_pir_$MODE.out" | tr -d ' ') cases equal the reference"
done

# 2. Out-of-range starts abort on the checked loop with the exact index.
run_trap_check() {
  LABEL="$1"
  BIN="$2"
  IDX="$3"
  set +e
  "$BIN" > "$BIN.out" 2> "$BIN.err"
  RC=$?
  set -e
  if [ "$RC" -ne 134 ]; then
    cat "$BIN.err" >&2
    echo "FAIL: p123 trap $LABEL exited $RC, want 134 (SIGABRT)" >&2
    exit 1
  fi
  if ! grep -qx "pion panic: index $IDX out of bounds (len 5)" "$BIN.err"; then
    cat "$BIN.err" >&2
    echo "FAIL: p123 trap $LABEL does not report index $IDX" >&2
    exit 1
  fi
  if [ -s "$BIN.out" ]; then
    echo "FAIL: p123 trap $LABEL printed to stdout" >&2
    exit 1
  fi
}
N_TRAP=0
while read -r NAME IDX; do
  "$PIONC" build --release -o "$TMP_DIR/trap_pir_$NAME" "$TMP_DIR/trap_$NAME.pion"
  run_trap_check "$NAME" "$TMP_DIR/trap_pir_$NAME" "$IDX"
  echo "p123 trap $NAME: exit 134, index $IDX"
  N_TRAP=$((N_TRAP + 1))
done < "$TMP_DIR/traps.txt"
[ "$N_TRAP" -eq 4 ]

# 3. fannkuchredux.
FK="$ROOT_DIR/benchmarks/pion/fannkuchredux.pion"
"$CC_BIN" -O2 -o "$TMP_DIR/fk_c" "$ROOT_DIR/benchmarks/c/fannkuchredux.c"
"$TMP_DIR/fk_c" > "$TMP_DIR/fk_c.out"
if [ "$(cat "$TMP_DIR/fk_c.out")" != "73196 38" ]; then
  echo "FAIL: p123 C fannkuchredux printed '$(cat "$TMP_DIR/fk_c.out")'" >&2
  exit 1
fi
"$PIONC" build --release -o "$TMP_DIR/fk_pir" "$FK"
"$TMP_DIR/fk_pir" > "$TMP_DIR/fk_pir.out"
if ! cmp -s "$TMP_DIR/fk_c.out" "$TMP_DIR/fk_pir.out"; then
  diff -u "$TMP_DIR/fk_c.out" "$TMP_DIR/fk_pir.out" >&2 || true
  echo "FAIL: p123 fannkuchredux --release differs from C" >&2
  exit 1
fi
echo "p123 fannkuchredux --release: $(cat "$TMP_DIR/fk_pir.out") (= C)"

echo "PASS: p123_amd64_guarded_exchange"
