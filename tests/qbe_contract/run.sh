#!/bin/sh
# K1: QBE backend contract check (SPEC.md "QBE backend contract check (K1)").
#   (a) `qbe -K` / PION_QBE_CHECK=1 checks every instruction after register
#       allocation and block layout against the emitter contract (vendor/qbe/
#       check.c: operation and class, operand kinds, register banks, `swap`
#       register to register) and the target's ABI tables against the platform
#       ABI at start-up (amd64/targ.c, arm64/targ.c). Here: the fixture passes
#       on all six targets through text and --obj, the checks ran (counter of
#       PION_QBE_CHECK_STATS), and the output is byte-identical with the check
#       off.
#   (b) check_abi.py: the prologues / epilogues / stack probes QBE really emits
#       for abi_frame.ssa, through the text emitter and the object writers, on
#       amd64_sysv, arm64, amd64_win and arm64_win, plus its mutation self-test.
# usage: run.sh <qbe>   (< 1 s; no pionc, no assembler, no Windows host needed)
set -eu

QBE="${1:?usage: run.sh <qbe>}"
# CI may run everything under PION_QBE_CHECK=1: this script switches it itself.
unset PION_QBE_CHECK PION_QBE_CHECK_ALL PION_QBE_CHECK_STATS
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
FIX="$DIR/abi_frame.ssa"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

N=0
for t in amd64_sysv amd64_apple amd64_win arm64 arm64_apple arm64_win; do
  "$QBE" -t "$t" -o "$TMP/off.s" "$FIX"
  PION_QBE_CHECK_STATS="$TMP/stats" "$QBE" -K -t "$t" -o "$TMP/on.s" "$FIX"
  cmp "$TMP/off.s" "$TMP/on.s"
  N=$((N + 1))
  if [ "$t" != amd64_apple ]; then
    "$QBE" -t "$t" --obj -o "$TMP/off.o" "$FIX"
    PION_QBE_CHECK=1 PION_QBE_CHECK_STATS="$TMP/stats" "$QBE" -t "$t" --obj -o "$TMP/on.o" "$FIX"
    cmp "$TMP/off.o" "$TMP/on.o"
    N=$((N + 1))
  fi
done
GOT=$(grep -c '^qbe-check target=[a-z0-9_]* fns=1 ins=[1-9][0-9]* violations=0$' "$TMP/stats")
if [ "$GOT" -ne "$N" ]; then
  cat "$TMP/stats" >&2
  echo "FAIL: K1(a) counted $GOT of $N checked runs" >&2
  exit 1
fi
# Off by default: no counter without -K / PION_QBE_CHECK=1.
PION_QBE_CHECK_STATS="$TMP/stats.off" "$QBE" -t amd64_sysv -o /dev/null "$FIX"
if [ -e "$TMP/stats.off" ]; then
  echo "FAIL: K1(a) ran without -K / PION_QBE_CHECK=1" >&2
  exit 1
fi
# A stack pointer moved in the body (salloc) passes on every target, rv64
# included, whose stack pointer is not the last of its GPRs.
DYN="$DIR/dyn_alloc.ssa"
for t in amd64_sysv amd64_win arm64 arm64_win rv64; do
  "$QBE" -K -t "$t" -o "$TMP/dyn.s" "$DYN"
done
grep -q 'sub sp, sp, t' "$TMP/dyn.s" || { cat "$TMP/dyn.s" >&2; echo "FAIL: K1(a) rv64 fixture moved no stack pointer" >&2; exit 1; }
echo "[PASS] K1(a) qbe -K / PION_QBE_CHECK=1: $N runs (6 targets, text + --obj) checked, 0 violations, output byte-identical to the check off; dynamic alloc on 5 targets incl. rv64"

# K1(a) C negative-control harness: cross-target ops, Ocall slot/mem, Oswap rglob/slot.
ROOT_DIR=$(CDPATH= cd -- "$DIR/../.." && pwd)
QBE_DIR="$ROOT_DIR/vendor/qbe"
QBE_BUILD="$(dirname -- "$QBE")/qbe-build"
CC_BIN="${CC:-}"
if [ -z "$CC_BIN" ]; then
  if command -v cc >/dev/null 2>&1; then CC_BIN=cc
  elif command -v gcc >/dev/null 2>&1; then CC_BIN=gcc
  else CC_BIN=clang; fi
fi
NEG_BIN="$TMP/check_neg"
if [ -f "$QBE_BUILD/check.o" ] && [ -f "$QBE_BUILD/util.o" ]; then
  NEG_OBJS=""
  for f in "$QBE_BUILD"/*.o "$QBE_BUILD"/amd64/*.o "$QBE_BUILD"/arm64/*.o "$QBE_BUILD"/rv64/*.o; do
    case "$f" in
      */main.o) continue ;;
    esac
    NEG_OBJS="$NEG_OBJS $f"
  done
  "$CC_BIN" -std=c99 -O2 -I"$QBE_DIR" "$DIR/check_neg.c" $NEG_OBJS -o "$NEG_BIN"
else
  "$CC_BIN" -std=c99 -O2 -I"$QBE_DIR" "$DIR/check_neg.c" \
    "$QBE_DIR/check.c" "$QBE_DIR/util.c" "$QBE_DIR/parse.c" "$QBE_DIR/abi.c" \
    "$QBE_DIR/cfg.c" "$QBE_DIR/mem.c" "$QBE_DIR/ssa.c" "$QBE_DIR/alias.c" \
    "$QBE_DIR/load.c" "$QBE_DIR/copy.c" "$QBE_DIR/fold.c" "$QBE_DIR/gvn.c" \
    "$QBE_DIR/gcm.c" "$QBE_DIR/simpl.c" "$QBE_DIR/ifopt.c" "$QBE_DIR/live.c" \
    "$QBE_DIR/spill.c" "$QBE_DIR/rega.c" "$QBE_DIR/emit.c" \
    "$QBE_DIR/amd64/targ.c" "$QBE_DIR/amd64/sysv.c" "$QBE_DIR/amd64/isel.c" \
    "$QBE_DIR/amd64/emit.c" "$QBE_DIR/amd64/winabi.c" "$QBE_DIR/amd64/elf.c" \
    "$QBE_DIR/arm64/targ.c" "$QBE_DIR/arm64/abi.c" "$QBE_DIR/arm64/isel.c" \
    "$QBE_DIR/arm64/emit.c" "$QBE_DIR/arm64/macho.c" \
    "$QBE_DIR/rv64/targ.c" "$QBE_DIR/rv64/abi.c" "$QBE_DIR/rv64/isel.c" \
    "$QBE_DIR/rv64/emit.c" -o "$NEG_BIN"
fi
"$NEG_BIN" pos_swap
"$NEG_BIN" pos_amd64_div_kd
"$NEG_BIN" pos_arm64_div_kl
NEG_CNT=0
for tc in \
  "neg_cross_op_amd64:must be lowered" \
  "neg_cross_op_arm64:must be lowered" \
  "neg_cross_op_rv64:must be lowered" \
  "neg_amd64_div_kl:no such class" \
  "neg_amd64_stoui:must be lowered" \
  "neg_call_slot:first operand kind" \
  "neg_call_mem:first operand kind" \
  "neg_swap_rsp:globally live" \
  "neg_swap_rbp:globally live" \
  "neg_swap_slot:swap operand is not a register" \
  "neg_swap_arm64_sp:globally live" \
  "neg_swap_arm64_x18:globally live"; do
  name="${tc%%:*}"
  expect="${tc#*:}"
  set +e
  OUT=$("$NEG_BIN" "$name" 2>&1)
  RC=$?
  set -e
  if [ "$RC" -ne 1 ] || ! printf '%s' "$OUT" | grep -q "$expect"; then
    echo "FAIL: K1(a) negative control $name (rc=$RC, expected '$expect'): $OUT" >&2
    exit 1
  fi
  NEG_CNT=$((NEG_CNT + 1))
done
echo "[PASS] K1(a) negative controls: 3 positive + $NEG_CNT negative cases rejected (cross-target ops, per-target op/class, Ocall slot/mem, Oswap rglob/slot)"

python3 "$DIR/check_abi.py" "$QBE" "$FIX" --self-test amd64_sysv arm64 amd64_win arm64_win
