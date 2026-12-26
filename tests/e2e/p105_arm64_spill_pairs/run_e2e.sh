#!/bin/sh
# P105: AArch64 local-slot and heap stp/ldp pairing (arm64_slotpair + sort_slot_runs).
#   1. white-box unit test of arm64_slotpair (local slots s >= 0, Oloaduw, FP
#      Kd/Ks, integer CON_Z stores, plus negative controls: arg slots < 0,
#      ldp Rt == Rt2, mixed kind/width, adjacency, alignment, imm7 range,
#      fp/lr/sp/non-zero RCon/CON_Z load/FP CON_Z store);
#   2. text asm: pairs appear where expected (including user_alloc, fp_pair,
#      zero_slot_pair, loaduw_pair, heap_zero_desc, sort_reordered_pos), never
#      in the 4 KB frame, every ldp has distinct registers, every pair offset
#      is w-aligned and <= 63*w;
#   3. execution: aarch64 cross + qemu when present (Linux), and on Darwin
#      ARM64 both text asm and direct Mach-O (--obj), with otool -tV checks and
#      an instruction-for-instruction comparison of the two objects' pairs.
set -eu

PIONC="${1:-}"
: "$PIONC"
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "$HERE/../../.." && pwd)
QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
QBE_BUILD="${PION_QBE_BUILD:-$ROOT_DIR/out/qbe-build}"
CC="${CC:-cc}"
EXPECT="spill_l=3f37c02ac spill_w=8fb4082c many_l=1ab3f6f many_w=8f5c850a bigframe=3f49f4818 user_alloc=123451a vsum=3f37c030f dyn=3f49f4813 fp_pair=5.00 zero_slot=180000005 loaduw=310000003 heap_zd=900:1 sort_ov=abb9cfd950607080 heap_bc=1234 sort_pos=550"
FUNCS="spill_l spill_w many_l many_w bigframe user_alloc vsum dyn fp_pair zero_slot_pair loaduw_pair heap_zero_desc sort_overlap_neg heap_base_clobber sort_reordered_pos"

if [ ! -x "$QBE" ]; then
  echo "FAIL: QBE binary not found at $QBE" >&2
  exit 1
fi
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. Unit test against the objects scripts/build-qbe.sh left in out/qbe-build.
if [ ! -f "$QBE_BUILD/arm64/isel.o" ]; then
  echo "FAIL: $QBE_BUILD/arm64/isel.o missing (run scripts/build-qbe.sh)" >&2
  exit 1
fi
"$CC" -std=c99 -O2 -I"$QBE_BUILD" -I"$ROOT_DIR/vendor/qbe" -c "$HERE/slotpair_unit.c" -o "$TMP_DIR/unit.o"
OBJS=$(find "$QBE_BUILD" -name '*.o' ! -path "$QBE_BUILD/main.o" | sort)
# shellcheck disable=SC2086
"$CC" "$TMP_DIR/unit.o" $OBJS -o "$TMP_DIR/unit"
"$TMP_DIR/unit"

# Lines of function $2 in asm/disassembly $1 that pair x29-relative cells
# outside the callee-save registers (x19-x28, d8-d15 are saved by the prologue).
fn_lines() {
  awk -v f="$2" '
    $0 ~ "^_?" f ":" { on = 1; next }
    on && /^_?[A-Za-z_][A-Za-z0-9_]*:/ { on = 0 }
    on && /end function/ { on = 0 }
    on { print }' "$1"
}
new_pairs() {
  case "$3" in
    x|w) fn_lines "$1" "$2" | grep -E "(ldp|stp)[[:space:]]+$3([0-9]|1[0-8]|zr), $3([0-9]+|zr), \[x29, #" || true ;;
    d)   fn_lines "$1" "$2" | grep -E "(ldp|stp)[[:space:]]+d([0-7]|1[6-9]|2[0-9]|30), d[0-9]+, \[x29, #" || true ;;
    s)   fn_lines "$1" "$2" | grep -E "(ldp|stp)[[:space:]]+s[0-9]+, s[0-9]+, \[x29, #" || true ;;
  esac
}
all_pairs() {
  fn_lines "$1" "$2" | grep -E "(ldp|stp)[[:space:]]+" || true
}
check_asm() { # $1 asm/disassembly, $2 label
  for spec in \
    spill_l:ldp:x spill_w:ldp:w many_l:stp:x many_l:ldp:x many_w:stp:w many_w:ldp:w \
    user_alloc:stp:x user_alloc:ldp:x vsum:ldp:x dyn:ldp:x \
    fp_pair:stp:d fp_pair:ldp:d fp_pair:stp:s fp_pair:ldp:s \
    loaduw_pair:ldp:w; do
    f=${spec%%:*}; rest=${spec#*:}; op=${rest%%:*}; r=${rest#*:}
    if ! new_pairs "$1" "$f" "$r" | grep -q "$op"; then
      echo "FAIL[$2]: no local-slot $op of $r registers in $f" >&2
      fn_lines "$1" "$f" >&2
      exit 1
    fi
  done
  # zero_slot_pair: dual xzr, mixed xzr, mixed wzr
  if ! fn_lines "$1" zero_slot_pair | grep -qE "stp[[:space:]]+xzr, xzr, \[x29, #" \
  || ! fn_lines "$1" zero_slot_pair | grep -qE "stp[[:space:]]+x[0-9]+, xzr, \[x29, #" \
  || ! fn_lines "$1" zero_slot_pair | grep -qE "stp[[:space:]]+w[0-9]+, wzr, \[x29, #"; then
    echo "FAIL[$2]: missing CON_Z slot stp pair in zero_slot_pair" >&2
    fn_lines "$1" zero_slot_pair >&2
    exit 1
  fi
  # loaduw_pair: heap Oloaduw pair as well as slot pair
  if ! fn_lines "$1" loaduw_pair | grep -qE "ldp[[:space:]]+w[0-9]+, w[0-9]+, \[x([0-9]|1[0-9]|2[0-8])\]"; then
    echo "FAIL[$2]: missing heap Oloaduw ldp pair in loaduw_pair" >&2
    fn_lines "$1" loaduw_pair >&2
    exit 1
  fi
  # heap_zero_desc: descending CON_Z stp, dual CON_Z stp, descending heap ldp
  if ! fn_lines "$1" heap_zero_desc | grep -qE "stp[[:space:]]+xzr, x[0-9]+, \[x0\]" \
  || ! fn_lines "$1" heap_zero_desc | grep -qE "stp[[:space:]]+xzr, xzr, \[x0, #(0x10|16)\]" \
  || ! fn_lines "$1" heap_zero_desc | grep -qE "ldp[[:space:]]+x[0-9]+, x[0-9]+, \[x1\]"; then
    echo "FAIL[$2]: missing heap CON_Z / descending ldp/stp in heap_zero_desc" >&2
    fn_lines "$1" heap_zero_desc >&2
    exit 1
  fi
  # sort_reordered_pos: sort_slot_runs turns interleaved stores/loads into >=2 stp and >=2 ldp
  n_stp=$(new_pairs "$1" sort_reordered_pos x | grep -c "stp" || true)
  n_ldp=$(new_pairs "$1" sort_reordered_pos x | grep -c "ldp" || true)
  if [ "$n_stp" -lt 2 ] || [ "$n_ldp" -lt 2 ]; then
    echo "FAIL[$2]: sort_reordered_pos expected >=2 stp and >=2 ldp (got stp=$n_stp ldp=$n_ldp)" >&2
    fn_lines "$1" sort_reordered_pos >&2
    exit 1
  fi
  # heap_base_clobber: descending ldr x0, [x0, #8]; ldr x1, [x0] must NOT pair (i->to == b0)
  if fn_lines "$1" heap_base_clobber | grep -qE "ldp[[:space:]]+"; then
    echo "FAIL[$2]: heap_base_clobber must not pair when first load clobbers base" >&2
    fn_lines "$1" heap_base_clobber >&2
    exit 1
  fi
  # bigframe must never pair local slots (imm7 overflow)
  if [ -n "$(new_pairs "$1" bigframe x)$(new_pairs "$1" bigframe w)$(new_pairs "$1" bigframe d)$(new_pairs "$1" bigframe s)" ]; then
    echo "FAIL[$2]: bigframe must not pair (imm7 overflow)" >&2
    fn_lines "$1" bigframe >&2
    exit 1
  fi
  for f in $FUNCS; do
    { new_pairs "$1" "$f" x; new_pairs "$1" "$f" w; new_pairs "$1" "$f" d; new_pairs "$1" "$f" s; } \
      | sed -E 's/.*(ldp|stp)[[:space:]]+([xwds])([0-9]+|zr), [xwds]([0-9]+|zr), \[x29, #(0x[0-9a-f]+|[0-9]+)\].*/\1 \2 \3 \4 \5/'
  done | while read -r op r a b off; do
    w=8; [ "$r" = w ] || [ "$r" = s ] && w=4
    off=$((off)) # otool prints hex offsets
    if [ "$op" = ldp ] && [ "$a" = "$b" ]; then
      echo "FAIL[$2]: ldp with Rt == Rt2 ($r$a)" >&2; exit 1
    fi
    if [ $((off % w)) -ne 0 ] || [ $((off / w)) -gt 63 ]; then
      echo "FAIL[$2]: pair offset $off out of imm7 range for $r" >&2; exit 1
    fi
  done
  echo "[PASS] $2: local-slot & heap stp/ldp shapes"
}

"$QBE" -t arm64 -o "$TMP_DIR/pairs.s" "$HERE/pairs.ssa"
check_asm "$TMP_DIR/pairs.s" "arm64 text asm"
# The prologue of a > 4 KB frame stays on single str (no pair offsets > 504).
if fn_lines "$TMP_DIR/pairs.s" bigframe | grep -qE "(ldp|stp)[[:space:]]+[xwds][0-9]+, [xwds][0-9]+, \[x29, #(5[1-9][0-9]|[6-9][0-9][0-9]|[0-9]{4,})\]"; then
  echo "FAIL: bigframe pair offset beyond imm7" >&2
  exit 1
fi

UNAME_M="$(uname -m)"
UNAME_S="$(uname -s)"
if [ "$UNAME_S" = Darwin ] && { [ "$UNAME_M" = arm64 ] || [ "$UNAME_M" = aarch64 ]; }; then
  "$QBE" -t arm64_apple -o "$TMP_DIR/pairs_apple.s" "$HERE/pairs.ssa"
  check_asm "$TMP_DIR/pairs_apple.s" "arm64_apple text asm"
  "$CC" -c "$TMP_DIR/pairs_apple.s" -o "$TMP_DIR/pairs_asm.o"
  "$QBE" -t arm64_apple --obj -o "$TMP_DIR/pairs_obj.o" "$HERE/pairs.ssa"
  for v in asm obj; do
    "$CC" -O2 "$HERE/driver.c" "$TMP_DIR/pairs_$v.o" -o "$TMP_DIR/run_$v"
    OUT="$("$TMP_DIR/run_$v")"
    if [ "$OUT" != "$EXPECT" ]; then
      echo "FAIL: arm64_apple $v execution: $OUT" >&2
      echo "      expected:            $EXPECT" >&2
      exit 1
    fi
    echo "[PASS] arm64_apple $v execution: $OUT"
  done
  if command -v otool >/dev/null 2>&1; then
    for v in asm obj; do
      otool -tV "$TMP_DIR/pairs_$v.o" | sed -E 's/^[0-9a-f]+[[:space:]]+//' > "$TMP_DIR/pairs_$v.dis"
    done
    check_asm "$TMP_DIR/pairs_obj.dis" "Mach-O --obj (otool -tV)"
    # The direct encoder and the system assembler agree on every pair.
    for f in $FUNCS; do
      for v in asm obj; do
        all_pairs "$TMP_DIR/pairs_$v.dis" "$f" > "$TMP_DIR/$f.$v"
      done
      if ! cmp -s "$TMP_DIR/$f.asm" "$TMP_DIR/$f.obj"; then
        echo "FAIL: $f: Mach-O --obj pairs differ from assembled text" >&2
        diff "$TMP_DIR/$f.asm" "$TMP_DIR/$f.obj" >&2 || true
        exit 1
      fi
    done
    echo "[PASS] Mach-O --obj stp/ldp encodings == assembler's"
  fi
elif [ "$UNAME_S" = Linux ] && { [ "$UNAME_M" = aarch64 ] || [ "$UNAME_M" = arm64 ]; }; then
  "$CC" -O2 "$HERE/driver.c" "$TMP_DIR/pairs.s" -o "$TMP_DIR/run_arm64"
  OUT="$("$TMP_DIR/run_arm64")"
  if [ "$OUT" != "$EXPECT" ]; then
    echo "FAIL: linux arm64 native execution: $OUT" >&2
    echo "      expected:                   $EXPECT" >&2
    exit 1
  fi
  echo "[PASS] linux arm64 native execution: $OUT"
  if command -v objdump >/dev/null 2>&1; then
    # The assembler's encoding of every pair, disassembled back, keeps its shape.
    objdump -d --no-show-raw-insn "$TMP_DIR/run_arm64" \
      | sed -E 's/^[[:space:]]*[0-9a-f]+:[[:space:]]+//; s/^([a-z]+)[[:space:]]+/\1\t/; s/<([A-Za-z_0-9]+)>:$/\1:/; s/^[0-9a-f]+ //' \
      > "$TMP_DIR/run_arm64.dis"
    check_asm "$TMP_DIR/run_arm64.dis" "linux arm64 objdump"
  fi
elif command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 && command -v qemu-aarch64 >/dev/null 2>&1; then
  aarch64-linux-gnu-gcc -static -O2 "$HERE/driver.c" "$TMP_DIR/pairs.s" -o "$TMP_DIR/run_arm64"
  OUT="$(qemu-aarch64 "$TMP_DIR/run_arm64")"
  if [ "$OUT" != "$EXPECT" ]; then
    echo "FAIL: aarch64 (qemu) execution: $OUT" >&2
    exit 1
  fi
  echo "[PASS] aarch64 qemu execution: $OUT"
else
  echo "[SKIP] P105 execution: not AArch64 and no aarch64-linux-gnu-gcc + qemu-aarch64 (text-asm checks only)"
fi
echo "P105 arm64 local-slot & heap stp/ldp pairing: OK"
