#!/bin/sh
set -eu

# Translation-validation gate for QBE's SSA optimisations
# (`tools/qbe_tv`, the `#verify` kernel; `tools/qbe_tv_cli`, the front end).
#
#   1. build `qbe-tv` with <pionc>;
#   2. compile tests/tv/opt_suite.pion and tests/lean/{codec,algos,captable}
#      to QBE SSA, run the real optimiser `<qbe> -d NMGK` and validate every
#      function's `After SSA construction` -> `After load elimination`
#      (`load.c` forwarding), `After load elimination` -> `After GCM`
#      (GVN, `simplcfg`, GCM), and `After GCM` -> `After rotate fusion`
#      (jump threading, if-conversion, `bitopt`, rotate fusion), with the
#      strict checker (`qbe-tv --trace`): 0 rejected; opt_suite also 0 skipped;
#      then swap a `jnz` of every opt_suite function after GCM, and after
#      rotate fusion: all rejected; the trace of
#      tests/e2e/p85_ror_bitops/rotfuse.ssa (rotate idioms, fused into `ror`)
#      and of tests/e2e/qbe_bswap_bytes/bswap.ssa (byte swaps) validate in full;
#   3. `qbe-tv --pair` on tests/tv/good (correct rewrites) and
#      `qbe-tv --pair --load` on tests/tv/load_good: all validated;
#   4. `qbe-tv --pair` on tests/tv/adversarial and `qbe-tv --pair --load` on
#      tests/tv/load_adversarial (miscompilations): every pair rejected;
#   5. tests/tv/qbe_bugs: reproducers of vendor/qbe bugs B1-B6 found by
#      qbe-tv + differential fuzzing and B7-B13 found by the Lean-model
#      review, built through text assembly and, where the target has it,
#      `--obj`, and run against exact expected results; their `-d NMGK` trace
#      validated by the strict checker (including bug10_load_shr_mask's
#      `ssa->load` window and a tampered B10 rejection check).
#
# usage: sh scripts/test-tv.sh <pionc> <qbe>

PIONC="${1:?usage: test-tv.sh <pionc> <qbe>}"
QBE="${2:?usage: test-tv.sh <pionc> <qbe>}"
case "$PIONC" in /*) ;; *) PIONC="$(pwd)/$PIONC" ;; esac
case "$QBE" in /*) ;; *) QBE="$(pwd)/$QBE" ;; esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export PION_QBE="$QBE"
if [ -z "${PION_RT_LIB:-}" ] && [ -f "$(dirname "$QBE")/libpionrt.a" ]; then
  export PION_RT_LIB="$(dirname "$QBE")/libpionrt.a"
fi

echo "=== [1/5] build qbe-tv ==="
PION_CACHE_DIR="$WORK/cas_cli" "$PIONC" build -o "$WORK/qbe-tv" "$ROOT_DIR/tools/qbe_tv_cli"
TV="$WORK/qbe-tv"

echo "=== [2/5] real qbe -d NMGK traces ==="
FAIL=0
for spec in "opt_suite:tests/tv/opt_suite.pion:strict" "codec:tests/lean/codec:" "algos:tests/lean/algos:" "captable:tests/lean/captable:"; do
  name=${spec%%:*}
  rest=${spec#*:}
  path=${rest%%:*}
  mode=${rest#*:}
  cas="$WORK/cas_$name"
  mkdir -p "$cas"
  PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$cas" "$PIONC" build --emit-staticlib "$WORK/$name.a" "$ROOT_DIR/$path" >/dev/null
  V=0; S=0; R=0; SSA_COUNT=0
  for ssa in "$cas"/ssa/*.ssa; do
    [ -f "$ssa" ] || continue
    SSA_COUNT=$((SSA_COUNT + 1))
    dump="$WORK/$name.$(basename "$ssa" .ssa).mg"
    "$QBE" -d NMGK -o /dev/null "$ssa" 2> "$dump"
    set +e
    if [ "$mode" = strict ]; then
      OUT=$("$TV" --trace "$dump" --strict)
    else
      OUT=$("$TV" --trace "$dump")
    fi
    RC=$?
    set -e
    printf '%s\n' "$OUT" | grep -v '^VALIDATED ' || true
    SUM=$(printf '%s\n' "$OUT" | tail -1)
    V=$((V + $(printf '%s' "$SUM" | sed -n 's/.*validated=\([0-9]*\).*/\1/p')))
    S=$((S + $(printf '%s' "$SUM" | sed -n 's/.*skipped=\([0-9]*\).*/\1/p')))
    R=$((R + $(printf '%s' "$SUM" | sed -n 's/.*rejected=\([0-9]*\).*/\1/p')))
    if [ "$RC" -ne 0 ]; then
      FAIL=1
    fi
  done
  if [ "$SSA_COUNT" -eq 0 ]; then
    echo "FAIL: $name produced 0 CAS .ssa files in $cas/ssa" >&2
    exit 1
  fi
  echo "$name: ssa_files=$SSA_COUNT validated=$V skipped=$S rejected=$R"
done
if [ "$FAIL" -ne 0 ]; then
  echo "FAIL: real QBE optimisations were not all validated" >&2
  exit 1
fi
# Rotate idioms (tests/e2e/p85_ror_bitops/rotfuse.ssa): QBE fuses them into
# `ror` (main.c `fuse_rotate`, the last pass of the validated window, before
# the ABI lowering), so their trace must validate in full, the fused `ror`
# included.
"$QBE" -d NMGK -o /dev/null "$ROOT_DIR/tests/e2e/p85_ror_bitops/rotfuse.ssa" 2> "$WORK/rotfuse.mg"
set +e
OUT=$("$TV" --trace "$WORK/rotfuse.mg" --strict)
RC=$?
set -e
SUM=$(printf '%s\n' "$OUT" | tail -1)
echo "rotfuse: $SUM"
if [ "$RC" -ne 0 ] || [ "$(printf '%s' "$SUM" | sed -n 's/.*rejected=\([0-9]*\).*/\1/p')" != 0 ] \
  || [ "$(printf '%s' "$SUM" | sed -n 's/.*skipped=\([0-9]*\).*/\1/p')" != 0 ]; then
  printf '%s\n' "$OUT" | grep -v '^VALIDATED ' >&2 || true
  echo "FAIL: rotate-idiom trace not fully validated" >&2
  exit 1
fi
# The fused `ror`s really are in the validated snapshot.
NROR=$(awk '/^> /{rf = ($0 == "> After rotate fusion:")} rf && / ror /{n++} END{print n+0}' "$WORK/rotfuse.mg")
echo "rotfuse: $NROR ror instructions after rotate fusion"
if [ "$NROR" -lt 8 ]; then
  echo "FAIL: expected the rotate idioms of rotfuse.ssa fused into ror" >&2
  exit 1
fi

# Byte swaps (tests/e2e/qbe_bswap_bytes/bswap.ssa): `bswap` is the validator
# operator `UnOp.Bswap`, and the whole trace validates.
"$QBE" -d NMGK -o /dev/null "$ROOT_DIR/tests/e2e/qbe_bswap_bytes/bswap.ssa" 2> "$WORK/bswap.mg"
set +e
OUT=$("$TV" --trace "$WORK/bswap.mg" --strict)
RC=$?
set -e
SUM=$(printf '%s\n' "$OUT" | tail -1)
echo "bswap: $SUM"
if [ "$RC" -ne 0 ] || [ "$(printf '%s' "$SUM" | sed -n 's/.*rejected=\([0-9]*\).*/\1/p')" != 0 ] \
  || [ "$(printf '%s' "$SUM" | sed -n 's/.*skipped=\([0-9]*\).*/\1/p')" != 0 ]; then
  printf '%s\n' "$OUT" | grep -v '^VALIDATED ' >&2 || true
  echo "FAIL: bswap trace not fully validated" >&2
  exit 1
fi

echo "=== [2b/5] tampered real traces: swapped jnz targets after GCM / rotate fusion ==="
for snap in "After GCM" "After rotate fusion"; do
for dump in "$WORK"/opt_suite.*.mg; do
  awk -v snap="> $snap:" '
    /^\*\*\*\* Function / { fn = $3; done = 0 }
    /^> / { gcm = ($0 == snap) }
    gcm && !done && /^\tjnz / {
      n = split($0, p, ", ")
      if (n == 3 && p[2] != p[3]) {
        print p[1] ", " p[3] ", " p[2]
        print fn > "/dev/stderr"
        done = 1
        next
      }
    }
    { print }
  ' "$dump" > "$dump.bad" 2> "$dump.names"
  set +e
  OUT=$("$TV" --trace "$dump.bad")
  set -e
  T=0; M=0
  while IFS= read -r f; do
    T=$((T + 1))
    if printf '%s\n' "$OUT" | grep -q "^REJECTED $f: "; then
      M=$((M + 1))
    else
      echo "FAIL: tampered $f was not rejected" >&2
      printf '%s\n' "$OUT" | grep " $f" >&2 || true
      exit 1
    fi
  done < "$dump.names"
  echo "tampered ($snap): $M/$T functions rejected"
done
done

echo "=== [3/5] correct rewrites (tests/tv/good, tests/tv/load_good) ==="
for before in "$ROOT_DIR"/tests/tv/good/*.before.ssa; do
  after=${before%.before.ssa}.after.ssa
  case_name=$(basename "$before" .before.ssa)
  if OUT=$("$TV" --pair "$before" "$after" --strict); then
    echo "VALIDATED $case_name"
  else
    printf '%s\n' "$OUT" >&2
    echo "FAIL: correct rewrite $case_name not validated" >&2
    exit 1
  fi
done
for before in "$ROOT_DIR"/tests/tv/load_good/*.before.ssa; do
  after=${before%.before.ssa}.after.ssa
  case_name=$(basename "$before" .before.ssa)
  if OUT=$("$TV" --pair "$before" "$after" --load --strict); then
    echo "VALIDATED load/$case_name"
  else
    printf '%s\n' "$OUT" >&2
    echo "FAIL: correct load rewrite $case_name not validated" >&2
    exit 1
  fi
done

echo "=== [4/5] adversarial miscompilations (tests/tv/adversarial, tests/tv/load_adversarial) ==="
N=0
for before in "$ROOT_DIR"/tests/tv/adversarial/*.before.ssa; do
  after=${before%.before.ssa}.after.ssa
  case_name=$(basename "$before" .before.ssa)
  set +e
  OUT=$("$TV" --pair "$before" "$after")
  RC=$?
  set -e
  if [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -q '^REJECTED '; then
    echo "REJECTED $case_name: $(printf '%s\n' "$OUT" | sed -n 's/^REJECTED [^:]*: //p' | head -1)"
    N=$((N + 1))
  else
    printf '%s\n' "$OUT" >&2
    echo "FAIL: miscompilation $case_name was not rejected (rc=$RC)" >&2
    exit 1
  fi
done
if [ "$N" -lt 10 ]; then
  echo "FAIL: only $N adversarial cases" >&2
  exit 1
fi
echo "adversarial: $N/$N rejected"
LN=0
for before in "$ROOT_DIR"/tests/tv/load_adversarial/*.before.ssa; do
  after=${before%.before.ssa}.after.ssa
  case_name=$(basename "$before" .before.ssa)
  set +e
  OUT=$("$TV" --pair "$before" "$after" --load)
  RC=$?
  set -e
  if [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -q '^REJECTED '; then
    echo "REJECTED load/$case_name: $(printf '%s\n' "$OUT" | sed -n 's/^REJECTED [^:]*: //p' | head -1)"
    LN=$((LN + 1))
  else
    printf '%s\n' "$OUT" >&2
    echo "FAIL: load miscompilation $case_name was not rejected (rc=$RC)" >&2
    exit 1
  fi
done
if [ "$LN" -lt 6 ]; then
  echo "FAIL: only $LN load adversarial cases" >&2
  exit 1
fi
echo "load_adversarial: $LN/$LN rejected"

echo "=== [5/5] vendor/qbe miscompilation regressions (tests/tv/qbe_bugs) ==="
BUGS="$ROOT_DIR/tests/tv/qbe_bugs"
"$QBE" -o "$WORK/qbe_bugs.s" "$BUGS/qbe_bugs.ssa"
cc "$WORK/qbe_bugs.s" "$BUGS/driver.c" -o "$WORK/qbe_bugs_asm"
printf "asm: "
"$WORK/qbe_bugs_asm"
# --obj emits arm64_apple Mach-O / amd64_sysv ELF64 only.
case "$(uname -s):$(uname -m)" in
  Darwin:arm64|Linux:x86_64|Linux:amd64)
    "$QBE" --obj -o "$WORK/qbe_bugs.o" "$BUGS/qbe_bugs.ssa"
    cc "$WORK/qbe_bugs.o" "$BUGS/driver.c" -o "$WORK/qbe_bugs_obj"
    printf "obj: "
    "$WORK/qbe_bugs_obj"
    ;;
  *) echo "obj: --obj not supported on $(uname -s) $(uname -m), skipped" ;;
esac
"$QBE" -d NMGK -o /dev/null "$BUGS/qbe_bugs.ssa" 2> "$WORK/qbe_bugs.mg"
set +e
OUT=$("$TV" --trace "$WORK/qbe_bugs.mg" --strict)
set -e
printf '%s\n' "$OUT"
# bug10's `ssa->load` window (`load.c` forwarding) now validates; slot
# coalescing still marks its middle window skipped. bug11c/d use class s.
# Every other reproducer must validate in full.
for f in bug1_dedupjmp_lowbits bug2_phi_class bug3_dwl_shr32 bug4a_amd64_jnz_l_and \
         bug4b_amd64_jnz_l_neg bug4c_amd64_sel_l_and bug5_amd64_shift_zflag \
         bug6_amd64_shift_imm bug7_dwl_phi_retry bug8_dwl_phi_cycle bug9_gvn_jnz_retl \
         bug11a_promote_loadsw bug11b_promote_loaduw bug12_cnew_l_result \
         bug7b_dwl_nested_cycle bug13_phi_width_l bug13_phi_width_w; do
  if ! printf '%s\n' "$OUT" | grep -qx "VALIDATED $f"; then
    echo "FAIL: qbe_bugs trace: $f not validated" >&2
    exit 1
  fi
done
if ! printf '%s\n' "$OUT" | grep -qE '^SKIPPED bug10_load_shr_mask: .*ssa->load: ok;'; then
  echo "FAIL: qbe_bugs trace: bug10_load_shr_mask ssa->load did not validate" >&2
  exit 1
fi
if printf '%s\n' "$OUT" | grep -E '^(REJECTED|SKIPPED) ' |
   grep -Evq '^SKIPPED (bug10_load_shr_mask|bug11c_promote_s_loadsw|bug11d_promote_s_loaduw): '; then
  echo "FAIL: qbe_bugs trace: unexpected rejection" >&2
  exit 1
fi
# Tamper bug10_load_shr_mask's `After load elimination:` snapshot (drop the
# `& 255` mask, recreating B10): qbe-tv must reject it.
awk '
  /^\*\*\*\* Function / { in_b10 = ($3 == "bug10_load_shr_mask" || $3 == "$bug10_load_shr_mask") }
  /^> / { in_le = (in_b10 && $0 == "> After load elimination:") }
  in_le && / and .*, 255$/ { sub(/ and /, " copy "); sub(/, 255$/, ""); tampered = 1 }
  { print }
  END { if (!tampered) exit 2 }
' "$WORK/qbe_bugs.mg" > "$WORK/qbe_bugs.b10_bad.mg"
set +e
OUT_BAD=$("$TV" --trace "$WORK/qbe_bugs.b10_bad.mg")
RC_BAD=$?
set -e
if [ "$RC_BAD" -ne 1 ] || ! printf '%s\n' "$OUT_BAD" | grep -q '^REJECTED bug10_load_shr_mask: .*ssa->load:'; then
  printf '%s\n' "$OUT_BAD" >&2
  echo "FAIL: tampered bug10_load_shr_mask was not rejected" >&2
  exit 1
fi
echo "qbe_bugs: asm + obj exact, trace 17/17 validated + bug10 ssa->load validated & tampered B10 rejected"
echo "PASS: test-tv"
