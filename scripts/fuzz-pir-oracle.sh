#!/bin/sh
# Standing multi-seed structural differential oracle + RC lifetime shape fuzzer
# (outside CI's 3-minute budget). Pre-builds libpionrt_asan.a once and reuses it
# across all seeds and shape families.
#
# Usage:
#   sh scripts/fuzz-pir-oracle.sh <pionc> [num_seeds] [start_seed] [cases_per_seed]
#
# Environment:
#   PION_FUZZ_SHAPES=1|0   Run the 7 RC shape families + owned_anchor regression (default: 1)
#   PION_RT_ASAN_LIB=PATH  Reuse a pre-built libpionrt_asan.a
set -eu
PIONC="${1:?usage: fuzz-pir-oracle.sh <pionc> [num_seeds] [start_seed] [cases_per_seed]}"
NUM_SEEDS="${2:-25}"
START_SEED="${3:-1}"
CASES="${4:-16}"
SHAPES="${PION_FUZZ_SHAPES:-1}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SHAPES_GEN="$ROOT_DIR/scripts/fuzz-rc-shapes.py"

case "$SHAPES" in
  0|1) ;;
  *) echo "fuzz-pir-oracle.sh: invalid PION_FUZZ_SHAPES='$SHAPES' (expected 0 or 1)" >&2; exit 2 ;;
esac

TMP_ASAN=""
TMP_SHAPES=""
cleanup() {
  [ -z "$TMP_ASAN" ] || rm -rf "$TMP_ASAN"
  [ -z "$TMP_SHAPES" ] || rm -rf "$TMP_SHAPES"
}
trap cleanup EXIT INT TERM

if [ -z "${PION_RT_ASAN_LIB:-}" ] || [ ! -f "${PION_RT_ASAN_LIB}" ]; then
  TMP_ASAN=$(mktemp -d)
  if CC="${CC:-cc}" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_ASAN/libpionrt_asan.a" >/dev/null 2>&1; then
    export PION_RT_ASAN_LIB="$TMP_ASAN/libpionrt_asan.a"
  fi
fi

PY=""
if [ "$SHAPES" = "1" ]; then
  if command -v python3 >/dev/null 2>&1; then
    PY="python3"
  elif command -v python >/dev/null 2>&1; then
    PY="python"
  else
    echo "FAIL [fuzz-pir-oracle]: python3/python required for PION_FUZZ_SHAPES=1" >&2
    exit 1
  fi
  TMP_SHAPES=$(mktemp -d)
  mkdir -p "$TMP_SHAPES/cas"
  if [ "$(uname -s)" = "Darwin" ]; then
    SHAPE_ASAN_OPTS="symbolize=0:detect_leaks=0:abort_on_error=1:malloc_fill_byte=170:free_fill_byte=221:max_free_fill_size=65536"
  else
    SHAPE_ASAN_OPTS="detect_leaks=0:abort_on_error=1:malloc_fill_byte=170:free_fill_byte=221:max_free_fill_size=65536"
  fi
  if [ -n "${PION_RT_ASAN_LIB:-}" ] && [ -f "${PION_RT_ASAN_LIB}" ]; then
    SHAPE_MODES="dev,rel,asan-dev,asan-rel"
  elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
    echo "FAIL [fuzz-pir-oracle]: ASan runtime required (PION_REQUIRE_SANITIZERS=1) but libpionrt_asan.a is unavailable" >&2
    exit 1
  else
    SHAPE_MODES="dev,rel"
    echo "[WARN] fuzz-pir-oracle.sh: libpionrt_asan.a unavailable; running RC shapes in $SHAPE_MODES only" >&2
  fi
fi

# Runs every .pion file under $2 for family $1 with dev vs rel byte-for-byte parity
# plus ASan free_fill_byte=221 checks when PION_RT_ASAN_LIB is available.
# Sets LAST_FAMILY_PASSED to the total checked function count.
run_shape_family() {
  fam="$1"
  fam_dir="$2"
  expected="$3"
  label="$4"
  fam_ran=0
  for src in "$fam_dir"/*.pion; do
    [ -f "$src" ] || { echo "FAIL [$label family=$fam]: no generated .pion files" >&2; exit 1; }
    base="$(basename "$src")"
    if ! PION_CACHE_DIR="$TMP_SHAPES/cas" "$PIONC" build -o "$TMP_SHAPES/bin_dev" "$src" >"$TMP_SHAPES/build.log" 2>&1; then
      echo "FAIL [$label family=$fam mode=dev-build file=$base]:" >&2
      tail -n 30 "$TMP_SHAPES/build.log" >&2
      exit 1
    fi
    if ! "$TMP_SHAPES/bin_dev" >"$TMP_SHAPES/out_dev" 2>"$TMP_SHAPES/err_dev"; then
      echo "FAIL [$label family=$fam mode=dev file=$base]: runtime failure" >&2
      tail -n 20 "$TMP_SHAPES/out_dev" "$TMP_SHAPES/err_dev" >&2
      exit 1
    fi
    n_lines="$(grep -c '=' "$TMP_SHAPES/out_dev" || true)"
    n_bad="$(grep '=' "$TMP_SHAPES/out_dev" | grep -vc '=1066$' || true)"
    if [ "$n_lines" -eq 0 ] || [ "$n_bad" -ne 0 ]; then
      echo "FAIL [$label family=$fam mode=dev file=$base]: $n_bad/$n_lines not 1066" >&2
      grep '=' "$TMP_SHAPES/out_dev" | grep -v '=1066$' | head -n 12 >&2 || true
      exit 1
    fi

    if ! PION_CACHE_DIR="$TMP_SHAPES/cas" "$PIONC" build --release -o "$TMP_SHAPES/bin_rel" "$src" >"$TMP_SHAPES/build.log" 2>&1; then
      echo "FAIL [$label family=$fam mode=rel-build file=$base]:" >&2
      tail -n 30 "$TMP_SHAPES/build.log" >&2
      exit 1
    fi
    if ! "$TMP_SHAPES/bin_rel" >"$TMP_SHAPES/out_rel" 2>"$TMP_SHAPES/err_rel"; then
      echo "FAIL [$label family=$fam mode=rel file=$base]: runtime failure" >&2
      tail -n 20 "$TMP_SHAPES/out_rel" "$TMP_SHAPES/err_rel" >&2
      exit 1
    fi
    if ! cmp -s "$TMP_SHAPES/out_dev" "$TMP_SHAPES/out_rel"; then
      echo "FAIL [$label family=$fam file=$base]: dev vs release byte mismatch!" >&2
      diff -u "$TMP_SHAPES/out_dev" "$TMP_SHAPES/out_rel" | head -n 20 >&2 || true
      exit 1
    fi

    if [ "$SHAPE_MODES" = "dev,rel,asan-dev,asan-rel" ]; then
      for amode in dev rel; do
        aflag=""
        [ "$amode" = "rel" ] && aflag="--release"
        if ! PION_CACHE_DIR="$TMP_SHAPES/cas" "$PIONC" build $aflag --emit-obj "$TMP_SHAPES/a.o" "$src" >"$TMP_SHAPES/build.log" 2>&1; then
          echo "FAIL [$label family=$fam mode=asan-$amode-build file=$base]:" >&2
          tail -n 30 "$TMP_SHAPES/build.log" >&2
          exit 1
        fi
        if ! "${CC:-cc}" -fsanitize=address "$TMP_SHAPES/a.o" "$PION_RT_ASAN_LIB" -lm -lpthread -o "$TMP_SHAPES/a" >"$TMP_SHAPES/build.log" 2>&1; then
          echo "FAIL [$label family=$fam mode=asan-$amode-link file=$base]:" >&2
          tail -n 30 "$TMP_SHAPES/build.log" >&2
          exit 1
        fi
        if ! ASAN_OPTIONS="$SHAPE_ASAN_OPTS" "$TMP_SHAPES/a" >"$TMP_SHAPES/out_asan" 2>"$TMP_SHAPES/err_asan"; then
          echo "FAIL [$label family=$fam mode=asan-$amode file=$base]: ASan/runtime failure" >&2
          tail -n 20 "$TMP_SHAPES/out_asan" >&2 || true
          tail -n 30 "$TMP_SHAPES/err_asan" >&2 || true
          exit 1
        fi
        if ! cmp -s "$TMP_SHAPES/out_dev" "$TMP_SHAPES/out_asan"; then
          echo "FAIL [$label family=$fam mode=asan-$amode file=$base]: dev vs asan-$amode byte mismatch!" >&2
          diff -u "$TMP_SHAPES/out_dev" "$TMP_SHAPES/out_asan" | head -n 20 >&2 || true
          exit 1
        fi
      done
    fi
    fam_ran=$((fam_ran + n_lines))
  done
  if [ "$fam_ran" -ne "$expected" ]; then
    echo "FAIL [$label family=$fam]: expected $expected results, got $fam_ran" >&2
    exit 1
  fi
  LAST_FAMILY_PASSED="$fam_ran"
}

TOTAL_REG=0
TOTAL_SHAPE_FNS=0
if [ "$SHAPES" = "1" ]; then
  REG_DIR="$TMP_SHAPES/reg"
  "$PY" "$SHAPES_GEN" --family owned_anchor --seed 0 --cases 0 --out "$REG_DIR" >"$REG_DIR.meta"
  read -r reg_fam reg_cnt _reg_files <"$REG_DIR.meta"
  run_shape_family "$reg_fam" "$REG_DIR/$reg_fam" "$reg_cnt" "regression"
  TOTAL_REG="$LAST_FAMILY_PASSED"
  echo "[REGRESSION] owned_anchor: $TOTAL_REG/$reg_cnt passed (modes=$SHAPE_MODES; repro: python3 scripts/fuzz-rc-shapes.py --family owned_anchor --seed 0 --cases 0 --out <dir>)"
fi

i=0
while [ "$i" -lt "$NUM_SEEDS" ]; do
  seed=$((START_SEED + i))
  if [ "$SHAPES" = "1" ]; then
    echo "[SEED $seed] repro: sh scripts/fuzz-pir-oracle.sh $PIONC 1 $seed $CASES"
    echo "[SEED $seed] shapes-repro: python3 scripts/fuzz-rc-shapes.py --seed $seed --cases $CASES --out <dir>"
  fi
  PION_ORACLE_SEED="$seed" PION_ORACLE_CASES="$CASES" \
    sh "$ROOT_DIR/tests/e2e/pir_diff_oracle/run_e2e.sh" "$PIONC"
  if [ "$SHAPES" = "1" ]; then
    SEED_DIR="$TMP_SHAPES/s${seed}"
    rm -rf "$SEED_DIR"
    "$PY" "$SHAPES_GEN" --seed "$seed" --cases "$CASES" --out "$SEED_DIR" >"$SEED_DIR.meta"
    seed_summary=""
    seed_fns=0
    while read -r fam cnt _nfiles; do
      [ -n "$fam" ] || continue
      run_shape_family "$fam" "$SEED_DIR/$fam" "$cnt" "seed=$seed"
      seed_fns=$((seed_fns + LAST_FAMILY_PASSED))
      seed_summary="${seed_summary:+$seed_summary }${fam}=${LAST_FAMILY_PASSED}/${cnt}"
    done <"$SEED_DIR.meta"
    rm -rf "$SEED_DIR" "$SEED_DIR.meta"
    TOTAL_SHAPE_FNS=$((TOTAL_SHAPE_FNS + seed_fns))
    echo "[SEED $seed] shapes: $seed_summary (modes=$SHAPE_MODES, ${seed_fns} passed)"
  fi
  i=$((i + 1))
done
if [ "$SHAPES" = "1" ]; then
  echo "[PASS] fuzz-pir-oracle.sh: $NUM_SEEDS/$NUM_SEEDS seeds (start=$START_SEED cases=$CASES shapes=1 regression=$TOTAL_REG shape_fns=$TOTAL_SHAPE_FNS modes=$SHAPE_MODES) all matched!"
else
  echo "[PASS] fuzz-pir-oracle.sh: $NUM_SEEDS/$NUM_SEEDS seeds (start=$START_SEED cases=$CASES) all matched!"
fi
