#!/bin/sh
set -eu

NO_TESTS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --no-bench)
      PION_SKIP_BENCH=1
      export PION_SKIP_BENCH
      shift
      ;;
    --no-tests)
      NO_TESTS=1
      shift
      ;;
    -h|--help)
      echo "usage: sh scripts/bootstrap.sh [--no-bench] [--no-tests]"
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 1
      ;;
  esac
done

export PATH="/opt/homebrew/bin:/usr/bin:/bin:$PATH"

# Bypass macOS /usr/bin/{cc,clang,ar,strip,ld,git} xcrun shims (~17ms/call).
if [ "$(uname -s)" = "Darwin" ]; then
  _xc_dirs=""
  for _xc_tool in clang git; do
    _xc_p="$(xcrun --find "$_xc_tool" 2>/dev/null || true)"
    if [ -n "$_xc_p" ]; then
      _xc_d="$(dirname -- "$_xc_p")"
      case ":$_xc_dirs:$PATH:" in
        *":$_xc_d:"*) ;;
        *) _xc_dirs="${_xc_dirs:+$_xc_dirs:}$_xc_d" ;;
      esac
    fi
  done
  if [ -n "$_xc_dirs" ]; then
    export PATH="$_xc_dirs:$PATH"
  fi
  if [ -z "${SDKROOT:-}" ]; then
    _xc_sdk="$(xcrun --show-sdk-path 2>/dev/null || true)"
    if [ -n "$_xc_sdk" ]; then
      export SDKROOT="$_xc_sdk"
    fi
  fi
fi

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
COMPILER_DIR="$ROOT_DIR/compiler"
OUT_DIR="$ROOT_DIR/out"
mkdir -p "$OUT_DIR"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

export PION_QBE="$OUT_DIR/qbe"
export PION_RT_LIB="$OUT_DIR/libpionrt.a"

run_multicore_bench() {
  "$PIONC2" build -o "$TMP_DIR/multicore_bench" "$ROOT_DIR/tests/e2e/multicore_bench.pion"
  BENCH_NCPUS=""
  case "${PION_BENCH_NCPUS:-}" in
    ""|*[!0-9]*) ;;
    *)
      _ov=$(awk -v s="${PION_BENCH_NCPUS}" 'BEGIN { v=0; for(i=1;i<=length(s);i++){ d=substr(s,i,1)+0; if(v<1000000){ v=v*10+d; if(v>1000000) v=1000000 } } if(v>0) print v }')
      if [ -n "$_ov" ]; then BENCH_NCPUS="$_ov"; fi
      ;;
  esac
  if [ -z "$BENCH_NCPUS" ]; then
    BENCH_NCPUS="$(sysctl -n hw.activecpu 2>/dev/null || nproc 2>/dev/null || echo 4)"
    _cg_root="${PION_TEST_CGROUP_ROOT:-/sys/fs/cgroup}"
    _cg_proc="${PION_TEST_PROC_CGROUP:-/proc/self/cgroup}"
    if [ -r "$_cg_proc" ] && [ -d "$_cg_root" ]; then
      _cg_rel=$(awk -F: '$1 == "0" && $2 == "" { sub(/^0::/, ""); print; exit }' "$_cg_proc" 2>/dev/null || true)
      _cg_cur="${_cg_root}${_cg_rel}"
      while :; do
        if [ -r "$_cg_cur/cpu.max" ]; then
          _cg=$(awk 'NR==1 && $1 != "max" && $2 > 0 { q=int($1/$2); if (q<1) q=1; print q }' "$_cg_cur/cpu.max" 2>/dev/null || true)
          if [ -n "$_cg" ] && [ "$_cg" -lt "$BENCH_NCPUS" ] 2>/dev/null; then BENCH_NCPUS="$_cg"; fi
        fi
        [ "$_cg_cur" = "$_cg_root" ] && break
        _cg_parent="${_cg_cur%/*}"
        [ -z "$_cg_parent" ] || [ "$_cg_parent" = "$_cg_cur" ] && break
        _cg_cur="$_cg_parent"
      done
    fi
  fi
  PION_BENCH_NCPUS="$BENCH_NCPUS" "$TMP_DIR/multicore_bench"
}

# verify-all defers the timing-sensitive gate until background work is done.
# Reuse the toolchain without invalidating its .built-rev stamp.
if [ "${PION_BENCH_ONLY:-0}" = "1" ]; then
  PIONC2="$OUT_DIR/pionc2"
  export PION_CACHE_DIR="$TMP_DIR/cas_pionc2"
  mkdir -p "$PION_CACHE_DIR"
  run_multicore_bench
  exit 0
fi

. "$ROOT_DIR/scripts/toolchain.sh"
rm -f "$OUT_DIR/.built-rev"
start_rev=$(pion_clean_rev) || start_rev=

. "$ROOT_DIR/scripts/python.sh"
pion_python_init
. "$ROOT_DIR/scripts/need-built.sh"

PION_RT_CLI_LIB="$OUT_DIR/libpionrt_cli.a"
PION_RT_SIMD_LIB="$OUT_DIR/libpionrt_simd.a"

echo "=== [1/9] Build QBE + Runtime ==="
if [ "${PION_SKIP_QBE_BUILD:-0}" = "1" ] && [ -x "$PION_QBE" ]; then
  echo "Using pre-built $PION_QBE (PION_SKIP_QBE_BUILD=1)"
else
  sh "$ROOT_DIR/scripts/build-qbe.sh" "$PION_QBE"
  need_built build-qbe.sh "$PION_QBE"
fi
RT_SRC="$ROOT_DIR/runtime/pion_rt.c"
RT_HDR="$ROOT_DIR/runtime/pion_rt.h"
MATH_SRC="$ROOT_DIR/runtime/pion_math.c"
BUDGET_SRC="$ROOT_DIR/runtime/pion_budget_stub.c"
CLI_SRC="$ROOT_DIR/runtime/pion_cli.c"
# PION_SKIP_RT_TEST=1 reuses a libpionrt.a that test-runtime.sh or build-runtime.sh
# already built and size-gated, but only while it is newer than the runtime sources;
# otherwise the full test-runtime.sh (flags, strip, runtime size gate) runs.
if [ "${PION_SKIP_RT_TEST:-0}" = "1" ] && [ -f "$PION_RT_LIB" ] &&
  [ ! "$RT_SRC" -nt "$PION_RT_LIB" ] && [ ! "$RT_HDR" -nt "$PION_RT_LIB" ] &&
  [ ! "$MATH_SRC" -nt "$PION_RT_LIB" ] && [ ! "$BUDGET_SRC" -nt "$PION_RT_LIB" ]; then
  echo "Using pre-verified $PION_RT_LIB (PION_SKIP_RT_TEST=1)"
  # True when archive $1 is missing or older than any of the sources after it.
  pion_rt_stale() {
    _lib=$1
    shift
    [ -f "$_lib" ] || return 0
    for _src in "$@"; do
      [ ! "$_src" -nt "$_lib" ] || return 0
    done
    return 1
  }
  # libpionrt_cli.a also carries the SIMD members, and libpionrt_simd.a holds
  # them alone: both must be newer than every source they archive.
  _rt_cli_fresh=1
  if [ -f "$ROOT_DIR/runtime/pion_simd.c" ]; then
    set -- "$ROOT_DIR/runtime/pion_simd.c"
    for _simd_src in "$ROOT_DIR"/runtime/pion_simd_*.c; do
      [ ! -f "$_simd_src" ] || set -- "$@" "$_simd_src"
    done
    ! pion_rt_stale "$PION_RT_SIMD_LIB" "$RT_HDR" "$@" || _rt_cli_fresh=0
  else
    set --
  fi
  ! pion_rt_stale "$PION_RT_CLI_LIB" "$RT_SRC" "$RT_HDR" "$ROOT_DIR/runtime/pion_prof.h" \
    "$MATH_SRC" "$BUDGET_SRC" "$CLI_SRC" "$PION_RT_LIB" "$@" || _rt_cli_fresh=0
  if [ "$_rt_cli_fresh" -eq 1 ]; then
    echo "Using pre-built $PION_RT_CLI_LIB (PION_SKIP_RT_TEST=1)"
  else
    # The one runtime builder (scripts/build-runtime.sh): the same flags,
    # members and PION_CLI_SRC_ID as every other libpionrt_cli.a.
    CC="${CC:-cc}" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli --no-size-gate
  fi
else
  sh "$ROOT_DIR/scripts/test-runtime.sh"
fi
need_built "the runtime build" "$PION_RT_LIB" "$PION_RT_CLI_LIB" "$PION_RT_SIMD_LIB"

echo "=== [2/9] Stage 0: Bootstrap Seed -> out/pionc0 (zero MoonBit, pure C + QBE) ==="
T_S0_0=$(now_ms)
USED_STAGE0_OVERRIDE=0
SEED_GZ="$ROOT_DIR/bootstrap/pionc-seed.ssa.gz"
SEED_SSA=""
load_repo_seed() {
  if [ ! -f "$SEED_GZ" ]; then
    echo "FAIL: missing bootstrap seed $SEED_GZ (and PION_STAGE0_BIN / PION_STAGE0_SSA not set)" >&2
    exit 1
  fi
  SEED_SSA="$TMP_DIR/pionc-seed.ssa"
  gzip -dc "$SEED_GZ" > "$SEED_SSA" || return 1
  [ -s "$SEED_SSA" ] || return 1
  USED_STAGE0_OVERRIDE=0
}
run_stage0_print() {
  T_S0_1=$(now_ms) || return 1
  S0_MS=$((T_S0_1 - T_S0_0))
  S0_BYTES=$(wc -c < "$OUT_DIR/pionc0" | tr -d ' ') || return 1
  echo "Stage 0 (pionc0): build=${S0_MS} ms, size=${S0_BYTES} bytes"
}
run_stage1() {
  _cas_s1="$1"
  rm -rf "$_cas_s1" "$OUT_DIR/stage1.ssa" "$OUT_DIR/pionc1" || return 1
  mkdir -p "$_cas_s1" || return 1
  echo "=== [3/9] Stage 1: pionc0 -> out/pionc1 (fresh CAS) ==="
  T_S1_0=$(now_ms) || return 1
  PION_RT_LIB="$PION_RT_CLI_LIB" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$_cas_s1" "$OUT_DIR/pionc0" build \
    --emit-ssa "$OUT_DIR/stage1.ssa" \
    -o "$OUT_DIR/pionc1" \
    "$COMPILER_DIR/src/core" \
    "$COMPILER_DIR/src/cli" || return 1
  [ -s "$OUT_DIR/stage1.ssa" ] && [ -s "$OUT_DIR/pionc1" ] || return 1
  T_S1_1=$(now_ms) || return 1
  S1_MS=$((T_S1_1 - T_S1_0))
  S1_SSA_LINES=$(wc -l < "$OUT_DIR/stage1.ssa" | tr -d ' ') || return 1
  S1_SSA_BYTES=$(wc -c < "$OUT_DIR/stage1.ssa" | tr -d ' ') || return 1
  S1_BYTES=$(wc -c < "$OUT_DIR/pionc1" | tr -d ' ') || return 1
  echo "Stage 1 (pionc1): build=${S1_MS} ms, stage1.ssa=${S1_SSA_LINES} lines (${S1_SSA_BYTES} bytes), binary=${S1_BYTES} bytes"
}
CAS_S1="$TMP_DIR/cas_stage1"
if [ -n "${PION_STAGE0_BIN:-}" ]; then
  if [ "$PION_STAGE0_BIN" != "$OUT_DIR/pionc0" ]; then
    cp "$PION_STAGE0_BIN" "$OUT_DIR/pionc0"
  fi
  chmod +x "$OUT_DIR/pionc0"
  run_stage0_print
  if [ "${PION_STAGE0_ONLY:-0}" = "1" ]; then
    exit 0
  fi
  run_stage1 "$CAS_S1"
else
  if [ -n "${PION_STAGE0_SSA:-}" ]; then
    _s0_cand="$PION_STAGE0_SSA"
    if [ -f "$_s0_cand" ] && [ -s "$_s0_cand" ]; then
      case "$_s0_cand" in
        *.gz)
          if gzip -dc "$_s0_cand" > "$TMP_DIR/stage0-override.ssa" 2>/dev/null && [ -s "$TMP_DIR/stage0-override.ssa" ]; then
            SEED_SSA="$TMP_DIR/stage0-override.ssa"
            USED_STAGE0_OVERRIDE=1
            echo "Using PION_STAGE0_SSA override: $_s0_cand"
          else
            rm -f "$TMP_DIR/stage0-override.ssa"
          fi
          ;;
        *)
          SEED_SSA="$_s0_cand"
          USED_STAGE0_OVERRIDE=1
          echo "Using PION_STAGE0_SSA override: $_s0_cand"
          ;;
      esac
    fi
    if [ "$USED_STAGE0_OVERRIDE" -eq 0 ]; then
      echo "WARN: PION_STAGE0_SSA ($_s0_cand) missing, empty, or corrupt; falling back to bootstrap/pionc-seed.ssa.gz" >&2
      load_repo_seed
    fi
  else
    load_repo_seed
  fi
  UNAME_S=$(uname -s)
  UNAME_M=$(uname -m)
  CC_BIN="${CC:-cc}"
  if [ "$UNAME_S" = "Darwin" ]; then
    # Align Stage 0 QBE Mach-O & link deployment version with libpionrt_cli.a so
    # Apple ld never warns about minos mismatch on minor OS updates (e.g. 15.8 vs 15.0).
    DARWIN_VER=$(sh "$ROOT_DIR/scripts/macos-version.sh" "$UNAME_M")
  fi
  build_stage0() {
    _ssa="$1"
    rm -f "$TMP_DIR/pionc0.s" "$TMP_DIR/pionc0.o" "$OUT_DIR/pionc0" || return 1
    if [ "$UNAME_S" = "Darwin" ] && [ "$UNAME_M" = "x86_64" ]; then
      "$PION_QBE" -t amd64_apple -o "$TMP_DIR/pionc0.s" "$_ssa" &&
        "$CC_BIN" -arch x86_64 "-mmacosx-version-min=$DARWIN_VER" -Wl,-dead_strip "$TMP_DIR/pionc0.s" "$PION_RT_SIMD_LIB" "$PION_RT_CLI_LIB" -lm -lpthread -o "$OUT_DIR/pionc0"
    elif [ "$UNAME_S" = "Darwin" ]; then
      # Direct Mach-O .o from QBE: no text assembly through Apple `as`.
      "$PION_QBE" -t arm64_apple --obj --macos-ver "$DARWIN_VER" -o "$TMP_DIR/pionc0.o" "$_ssa" &&
        "$CC_BIN" "-mmacosx-version-min=$DARWIN_VER" -Wl,-dead_strip "$TMP_DIR/pionc0.o" "$PION_RT_SIMD_LIB" "$PION_RT_CLI_LIB" -lm -lpthread -o "$OUT_DIR/pionc0"
    elif [ "$UNAME_S" = "Linux" ] && [ "$UNAME_M" = "x86_64" ]; then
      "$PION_QBE" -t amd64_sysv --obj -o "$TMP_DIR/pionc0.o" "$_ssa" &&
        "$CC_BIN" "$TMP_DIR/pionc0.o" "$PION_RT_SIMD_LIB" "$PION_RT_CLI_LIB" -lm -lpthread -o "$OUT_DIR/pionc0"
    elif [ "$UNAME_S" = "Linux" ] && { [ "$UNAME_M" = "aarch64" ] || [ "$UNAME_M" = "arm64" ]; }; then
      "$PION_QBE" -t arm64 --obj -o "$TMP_DIR/pionc0.o" "$_ssa" &&
        "$CC_BIN" "$TMP_DIR/pionc0.o" "$PION_RT_SIMD_LIB" "$PION_RT_CLI_LIB" -lm -lpthread -o "$OUT_DIR/pionc0"
    elif [ "$UNAME_S" = "Linux" ] && [ "$UNAME_M" = "riscv64" ]; then
      "$PION_QBE" -t rv64 -o "$TMP_DIR/pionc0.s" "$_ssa" &&
        "$CC_BIN" "$TMP_DIR/pionc0.s" "$PION_RT_SIMD_LIB" "$PION_RT_CLI_LIB" -lm -lpthread -o "$OUT_DIR/pionc0"
    else
      echo "FAIL: unsupported host platform $UNAME_S/$UNAME_M for Stage 0 bootstrap" >&2
      exit 1
    fi
  }
  bootstrap_stage0_and_stage1() {
    _ssa="$1"
    _cas_s1="$2"
    T_S0_0=$(now_ms) || return 1
    build_stage0 "$_ssa" || return 1
    run_stage0_print || return 1
    run_stage1 "$_cas_s1" || return 1
  }
  if [ "${PION_STAGE0_ONLY:-0}" = "1" ]; then
    if ! build_stage0 "$SEED_SSA"; then
      if [ "$USED_STAGE0_OVERRIDE" -eq 1 ]; then
        echo "WARN: Stage 0 build failed with PION_STAGE0_SSA (${PION_STAGE0_SSA:-}); falling back to bootstrap/pionc-seed.ssa.gz" >&2
        rm -f "$TMP_DIR/pionc0.s" "$TMP_DIR/pionc0.o" "$OUT_DIR/pionc0"
        load_repo_seed
        T_S0_0=$(now_ms)
        build_stage0 "$SEED_SSA"
      else
        exit 1
      fi
    fi
    run_stage0_print
    exit 0
  fi
  if ! bootstrap_stage0_and_stage1 "$SEED_SSA" "$CAS_S1"; then
    if [ "$USED_STAGE0_OVERRIDE" -eq 1 ]; then
      echo "WARN: Stage 0/1 bootstrap failed with PION_STAGE0_SSA (${PION_STAGE0_SSA:-}); falling back to bootstrap/pionc-seed.ssa.gz" >&2
      rm -f "$TMP_DIR/pionc0.s" "$TMP_DIR/pionc0.o" "$OUT_DIR/pionc0" "$OUT_DIR/stage1.ssa" "$OUT_DIR/pionc1"
      rm -rf "$CAS_S1"
      CAS_S1="$TMP_DIR/cas_stage1_fallback"
      load_repo_seed
      bootstrap_stage0_and_stage1 "$SEED_SSA" "$CAS_S1"
    else
      exit 1
    fi
  fi
fi

echo "=== [4/9] Stage 2: pionc1 -> out/pionc2 (fresh CAS, pure pion native + multicore) ==="
CAS_S2="$TMP_DIR/cas_stage2"
mkdir -p "$CAS_S2"
T_S2_0=$(now_ms)
PION_RT_LIB="$PION_RT_CLI_LIB" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$CAS_S2" "$OUT_DIR/pionc1" build \
  --emit-ssa "$OUT_DIR/stage2.ssa" \
  -o "$OUT_DIR/pionc2" \
  "$COMPILER_DIR/src/core" \
  "$COMPILER_DIR/src/cli"
T_S2_1=$(now_ms)
S2_MS=$((T_S2_1 - T_S2_0))
S2_SSA_LINES=$(wc -l < "$OUT_DIR/stage2.ssa" | tr -d ' ')
S2_SSA_BYTES=$(wc -c < "$OUT_DIR/stage2.ssa" | tr -d ' ')
S2_BYTES=$(wc -c < "$OUT_DIR/pionc2" | tr -d ' ')
echo "Stage 2 (pionc2): build=${S2_MS} ms, stage2.ssa=${S2_SSA_LINES} lines (${S2_SSA_BYTES} bytes), binary=${S2_BYTES} bytes"

echo "=== [5/9] Fixed-Point Proof ==="
if command -v shasum >/dev/null 2>&1; then
  SHA_CMD="shasum -a 256"
else
  SHA_CMD="sha256sum"
fi
if pion_same_file "$OUT_DIR/stage1.ssa" "$OUT_DIR/stage2.ssa"; then
  $SHA_CMD "$OUT_DIR/stage1.ssa" "$OUT_DIR/stage2.ssa"
  echo "SSA fixed-point (Stage 1 == Stage 2): BIT-FOR-BIT IDENTICAL"
else
  echo "Stage 1 (seed) != Stage 2 (new codegen); running Stage 3 (pionc2 -> pionc3) to verify Stage 2 == Stage 3 fixed-point"
  CAS_S3="$TMP_DIR/cas_stage3"
  mkdir -p "$CAS_S3"
  PION_RT_LIB="$PION_RT_CLI_LIB" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$CAS_S3" "$OUT_DIR/pionc2" build \
    --emit-ssa "$OUT_DIR/stage3.ssa" \
    -o "$OUT_DIR/pionc3" \
    "$COMPILER_DIR/src/core" \
    "$COMPILER_DIR/src/cli"
  $SHA_CMD "$OUT_DIR/stage2.ssa" "$OUT_DIR/stage3.ssa"
  if ! pion_same_file "$OUT_DIR/stage2.ssa" "$OUT_DIR/stage3.ssa"; then
    echo "FAIL: Stage 2 and Stage 3 emit different SSA" >&2
    exit 1
  fi
  echo "SSA fixed-point (Stage 2 == Stage 3): BIT-FOR-BIT IDENTICAL"
fi

PIONC2="$OUT_DIR/pionc2"
export PION_CACHE_DIR="$TMP_DIR/cas_pionc2"
mkdir -p "$PION_CACHE_DIR"

echo "=== [6/9] Standalone pionc2 Gate: Compiler Unit Tests (pionc2 test compiler/src/core compiler/src/cli) ==="
if [ "${PION_DEFER_CORE_TEST:-0}" = "1" ]; then
  # verify-all.sh runs scripts/core-test.sh in its parallel pool instead.
  CORE_TEST_SUMMARY="deferred to the caller (PION_DEFER_CORE_TEST=1)"
  echo "Compiler unit tests: $CORE_TEST_SUMMARY"
elif [ "$NO_TESTS" -eq 1 ]; then
  CORE_TEST_SUMMARY="skipped (--no-tests)"
  echo "Compiler unit tests: $CORE_TEST_SUMMARY"
else
  CORE_TEST_SUMMARY=$(sh "$ROOT_DIR/scripts/core-test.sh" "$PIONC2")
  echo "$CORE_TEST_SUMMARY"
fi

echo "=== [7/9] Standalone pionc2 Gate: Self-check + All Frontend Fixtures ==="
SELF_CORE_OUT=$("$PIONC2" check --json --include-tests "$COMPILER_DIR/src/core")
printf 'pionc2 check compiler/src/core -> %s\n' "$SELF_CORE_OUT"
if [ "$SELF_CORE_OUT" != '{"ok":true,"diagnostics":[]}' ]; then
  echo "FAIL: pionc2 check compiler/src/core failed" >&2
  exit 1
fi

SELF_ALL_OUT=$("$PIONC2" check --json --include-tests "$COMPILER_DIR/src/core" "$COMPILER_DIR/src/cli")
printf 'pionc2 check core + cli        -> %s\n' "$SELF_ALL_OUT"
if [ "$SELF_ALL_OUT" != '{"ok":true,"diagnostics":[]}' ]; then
  echo "FAIL: pionc2 check core + cli failed" >&2
  exit 1
fi

OK_OUT=$("$PIONC2" check --json "$ROOT_DIR/tests/frontend/ok_full.pion")
printf 'ok_full.pion -> %s\n' "$OK_OUT"
if [ "$OK_OUT" != '{"ok":true,"diagnostics":[]}' ]; then
  echo "FAIL: ok_full.pion expected ok:true" >&2
  exit 1
fi
OKM_OUT=$("$PIONC2" check --json "$ROOT_DIR/tests/frontend/ok_mut_params.pion")
printf 'ok_mut_params.pion -> %s\n' "$OKM_OUT"
if [ "$OKM_OUT" != '{"ok":true,"diagnostics":[]}' ]; then
  echo "FAIL: ok_mut_params.pion expected ok:true" >&2
  exit 1
fi

expect_err_code_pionc2() {
  fixture="$1"
  code="$2"
  set +e
  out=$("$PIONC2" check --json "$ROOT_DIR/tests/frontend/$fixture")
  rc=$?
  set -e
  printf '%s -> %s (rc=%d)\n' "$fixture" "$out" "$rc"
  if [ "$rc" -eq 0 ]; then
    echo "FAIL: $fixture expected non-zero exit code" >&2
    exit 1
  fi
  if ! printf '%s' "$out" | grep -q "\"code\":\"$code\""; then
    echo "FAIL: $fixture expected error code $code" >&2
    exit 1
  fi
}

expect_err_code_pionc2 "err_parse.pion" "E_PARSE"
expect_err_code_pionc2 "err_missing_type.pion" "E_MISSING_TYPE"
expect_err_code_pionc2 "err_type_mismatch.pion" "E_TYPE_MISMATCH"
expect_err_code_pionc2 "err_non_exhaustive.pion" "E_NON_EXHAUSTIVE"
expect_err_code_pionc2 "err_not_send.pion" "E_NOT_SEND"
expect_err_code_pionc2 "err_use_after_move.pion" "E_USE_AFTER_MOVE"
expect_err_code_pionc2 "err_capability_missing.pion" "E_CAPABILITY_MISSING"
expect_err_code_pionc2 "err_mut_aliasing.pion" "E_MUT_ALIASING"
expect_err_code_pionc2 "err_verify_removed.pion" "E_VERIFY_REMOVED"

# `pionc extract-lean` CLI protocol (no Lean toolchain needed; the Lean side is scripts/test-lean.sh).
LEAN_OUT_DIR="$TMP_DIR/lean_extract"
EXTRACT_OUT=$("$PIONC2" extract-lean --json --out "$LEAN_OUT_DIR" "$ROOT_DIR/tests/lean/algos")
printf 'extract-lean tests/lean/algos -> %s\n' "$EXTRACT_OUT"
if ! printf '%s' "$EXTRACT_OUT" | grep -q '"ok":true' ||
  ! printf '%s' "$EXTRACT_OUT" | grep -q '"name":"algos"' ||
  ! printf '%s' "$EXTRACT_OUT" | grep -q '"name":"vlib"'; then
  echo "FAIL: pionc2 extract-lean tests/lean/algos" >&2
  exit 1
fi
for f in Pt/Algos.lean Px/Algos.lean Px/Algos/M0.lean Px/Vlib.lean; do
  if [ ! -s "$LEAN_OUT_DIR/$f" ]; then
    echo "FAIL: extract-lean did not write $f" >&2
    exit 1
  fi
done
if "$PIONC2" extract-lean --json "$ROOT_DIR/tests/lean/algos" > /dev/null 2>&1; then
  echo "FAIL: extract-lean without --out must fail" >&2
  exit 1
fi
EXTRACT_ERR=$("$PIONC2" extract-lean --json --out "$TMP_DIR/lean_err" "$ROOT_DIR/tests/frontend/err_type_mismatch.pion" || true)
if ! printf '%s' "$EXTRACT_ERR" | grep -q 'E_TYPE_MISMATCH' || [ -e "$TMP_DIR/lean_err" ]; then
  echo "FAIL: extract-lean must report diagnostics and write nothing: $EXTRACT_ERR" >&2
  exit 1
fi
echo "pionc2 extract-lean --json: PASS"

DEFS_OUT=$("$PIONC2" query defs --json "$ROOT_DIR/tests/frontend/ok_full.pion")
SIG_OUT=$("$PIONC2" query sig --json "$ROOT_DIR/tests/frontend/ok_full.pion")
CALLERS_OUT=$("$PIONC2" query callers --json "$ROOT_DIR/tests/frontend/ok_full.pion")
DEPS_OUT=$("$PIONC2" query deps --json "$ROOT_DIR/tests/frontend/ok_full.pion")
printf '%s' "$DEFS_OUT" | grep -q '"defs":\['
printf '%s' "$SIG_OUT" | grep -q '"sig_hash":'
printf '%s' "$CALLERS_OUT" | grep -q '"callers":\['
printf '%s' "$DEPS_OUT" | grep -q '"packages":\['
echo "pionc2 query defs/sig/callers/deps --json: PASS"

SIG_DIR="$TMP_DIR/sig_check"
mkdir -p "$SIG_DIR"
cp "$ROOT_DIR/tests/frontend/sig_v1.pion" "$SIG_DIR/mod.pion"
"$PIONC2" emit-sig "$SIG_DIR/mod.pion" > "$SIG_DIR/v1.pionsig"
cp "$ROOT_DIR/tests/frontend/sig_v2.pion" "$SIG_DIR/mod.pion"
"$PIONC2" emit-sig "$SIG_DIR/mod.pion" > "$SIG_DIR/v2.pionsig"
if ! pion_same_file "$SIG_DIR/v1.pionsig" "$SIG_DIR/v2.pionsig"; then
  echo "FAIL: emit-sig differs for a change of bodies alone" >&2
  exit 1
fi
echo "pionc2 emit-sig byte-for-byte stability: PASS"

echo "=== [8/9] Standalone pionc2 Gate: All E2E Tests (hello / adt_generics / multicore_bench / contracts) ==="
T_H0=$(now_ms)
"$PIONC2" build -o "$TMP_DIR/hello" "$ROOT_DIR/tests/e2e/hello.pion"
T_H1=$(now_ms)
HELLO_SIZE=$(wc -c < "$TMP_DIR/hello" | tr -d ' ')
HELLO_OUT=$("$TMP_DIR/hello")
echo "hello.pion (pionc2): cold build=$((T_H1 - T_H0)) ms, binary=${HELLO_SIZE} bytes, output='${HELLO_OUT}'"
if [ "$HELLO_OUT" != "hello pion" ]; then
  echo "FAIL: hello.pion output mismatch: '$HELLO_OUT'" >&2
  exit 1
fi
if [ "$HELLO_SIZE" -ge 81920 ]; then
  echo "FAIL: hello binary (${HELLO_SIZE} bytes) exceeds 80 KB (81920 bytes)" >&2
  exit 1
fi

"$PIONC2" build -o "$TMP_DIR/adt_generics" "$ROOT_DIR/tests/e2e/adt_generics.pion"
ADT_OUT=$("$TMP_DIR/adt_generics")
echo "$ADT_OUT"
ADT_EXP=$(printf 'ast=49\nbox=boxed:42\narr=28,len=3,cplen=5\nmap=100,has_beta=false,cp_beta=200,len=2\nsb=pion-ok\nclo=43\ni32wrap=true')
if [ "$ADT_OUT" != "$ADT_EXP" ]; then
  echo "FAIL: adt_generics.pion output mismatch!" >&2
  exit 1
fi

if [ "${PION_SKIP_BENCH:-0}" = "1" ]; then
  echo "multicore_bench: skipped (PION_SKIP_BENCH=1)"
else
  run_multicore_bench
fi

"$PIONC2" build --emit-ssa "$TMP_DIR/contracts_dev.ssa" -o "$TMP_DIR/contracts_dev" "$ROOT_DIR/tests/e2e/contracts.pion"
if ! grep -q "pion_debug_assert" "$TMP_DIR/contracts_dev.ssa"; then
  echo "FAIL: dev build missing pion_debug_assert" >&2
  exit 1
fi
set +e
"$TMP_DIR/contracts_dev" 2>/dev/null
DEV_RC=$?
set -e
echo "contracts dev exit code: $DEV_RC (expected non-zero)"
if [ "$DEV_RC" -eq 0 ]; then
  echo "FAIL: dev build did not abort on debug_assert" >&2
  exit 1
fi

"$PIONC2" build --release --emit-ssa "$TMP_DIR/contracts_rel.ssa" -o "$TMP_DIR/contracts_rel" "$ROOT_DIR/tests/e2e/contracts.pion"
if grep -q "pion_debug_assert" "$TMP_DIR/contracts_rel.ssa"; then
  echo "FAIL: --release SSA still contains pion_debug_assert!" >&2
  exit 1
fi
REL_OUT=$("$TMP_DIR/contracts_rel")
echo "contracts --release output: '$REL_OUT'"
if [ "$REL_OUT" != "release ok" ]; then
  echo "FAIL: release output mismatch" >&2
  exit 1
fi

echo "=== [9/9] Standalone pionc2 Gate: Global CAS + Incremental Speed + LRU Eviction + Zero target/ ==="
SRC_DIR="$TMP_DIR/pkg_cas"
mkdir -p "$SRC_DIR"
cat > "$SRC_DIR/main.pion" <<'EOF'
pub fn compute(x : Int) -> Int {
  x * 2 + 1
}
pub fn main(world : World) -> Int {
  io_println(world, compute(20).to_string())
  0
}
EOF

BEFORE_FILES=$(ls -A "$SRC_DIR" | tr '\n' ' ')
TC0=$(now_ms)
"$PIONC2" build "$SRC_DIR"
TC1=$(now_ms)
COLD_MS=$((TC1 - TC0))

TH0=$(now_ms)
"$PIONC2" build "$SRC_DIR"
TH1=$(now_ms)
HOT_MS=$((TH1 - TH0))

SIG1=$("$PIONC2" emit-sig "$SRC_DIR")
cat > "$SRC_DIR/main.pion" <<'EOF'
pub fn compute(x : Int) -> Int {
  x * 3 - 19
}
pub fn main(world : World) -> Int {
  io_println(world, compute(20).to_string())
  0
}
EOF
SIG2=$("$PIONC2" emit-sig "$SRC_DIR")
if [ "$SIG1" != "$SIG2" ]; then
  echo "FAIL: .pionsig changed on body-only edit!" >&2
  exit 1
fi

TI0=$(now_ms)
"$PIONC2" build "$SRC_DIR"
TI1=$(now_ms)
INCR_MS=$((TI1 - TI0))

AFTER_FILES=$(ls -A "$SRC_DIR" | tr '\n' ' ')
echo "CAS timing (pionc2): cold=${COLD_MS}ms, hot=${HOT_MS}ms, body-edit-incr=${INCR_MS}ms"
echo "Source dir files before='${BEFORE_FILES}' after='${AFTER_FILES}'"
if [ "$BEFORE_FILES" != "$AFTER_FILES" ]; then
  echo "FAIL: source dir polluted with build artifacts!" >&2
  exit 1
fi

RUN_OUT=$("$PIONC2" run "$SRC_DIR")
if [ "$RUN_OUT" != "41" ]; then
  echo "FAIL: pionc2 run output mismatch: '$RUN_OUT'" >&2
  exit 1
fi

LRU_CAS="$TMP_DIR/cas_lru"
mkdir -p "$LRU_CAS"
for k in 1 2 3 4 5; do
  F="$TMP_DIR/lru_${k}.pion"
  printf 'pub fn main(world : World) -> Int {\n  io_println(world, "item-%s")\n  0\n}\n' "$k" > "$F"
  PION_CACHE_DIR="$LRU_CAS" PION_CACHE_MAX_KB=4 "$PIONC2" build "$F"
done
INDEX_LINES=$(wc -l < "$LRU_CAS/index.tsv" | tr -d ' ')
OBJ_FILES=$(ls "$LRU_CAS/obj" | wc -l | tr -d ' ')
echo "LRU eviction test (5 builds, 4KB cap): index entries=${INDEX_LINES}, obj files=${OBJ_FILES}"
if [ "$INDEX_LINES" -ge 5 ] || [ "$OBJ_FILES" -ge 5 ]; then
  echo "FAIL: LRU eviction did not evict old CAS entries!" >&2
  exit 1
fi

pion_record_build "$start_rev" "$OUT_DIR/.built-rev" "$PIONC2" "$PION_QBE"

echo "=== SUMMARY ==="
echo "Stage 0 (pionc0): ${S0_MS} ms | ${S0_BYTES} bytes"
echo "Stage 1 (pionc1): ${S1_MS} ms | ${S1_BYTES} bytes | stage1.ssa=${S1_SSA_LINES} lines"
echo "Stage 2 (pionc2): ${S2_MS} ms | ${S2_BYTES} bytes | stage2.ssa=${S2_SSA_LINES} lines"
echo "Compiler unit tests : ${CORE_TEST_SUMMARY}"
echo "ALL 9 PURE-PION BOOTSTRAP & STANDALONE PIONC2 GATES PASSED!"
