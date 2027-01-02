#!/bin/sh
# Install the relocatable Pion toolchain to PREFIX (default: $HOME/.pion).
# Usage: sh scripts/install.sh [--prefix <dir>] [--no-bootstrap] [--test]
#   Installs the release compiler: bootstraps when out/ is missing or stale, then builds
#   out/pionc_release[.exe] from the bootstrapped compiler with scripts/build-pionc-release.sh
#   (the one official build of an installed or packaged pionc, so every official path has the
#   same `cache_fp.front`). Source installs skip the compiler unit test suite by default
#   (bootstrap, fixed-point proof, smoke gates, and `pionc doctor` still run); pass --test
#   to run it. --no-bootstrap does not bootstrap from the seed: it installs an
#   existing out/pionc_release[.exe], or builds it the same way from the available bootstrapped
#   out/pionc* first. PIONC=<path> installs that compiler binary as it is (the caller's choice,
#   outside that promise).
#   Windows uses the same build-release.sh as the Windows release.yml job.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR="$ROOT_DIR/out"
PREFIX="${HOME:-/tmp}/.pion"
NO_BOOTSTRAP=0
RUN_TESTS=0
RAN_CORE_TESTS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix)
      [ $# -ge 2 ] || { echo "error: --prefix requires a directory" >&2; exit 1; }
      PREFIX="$2"
      shift 2
      ;;
    --prefix=*)
      PREFIX="${1#--prefix=}"
      shift
      ;;
    --no-bootstrap)
      NO_BOOTSTRAP=1
      shift
      ;;
    --test)
      RUN_TESTS=1
      shift
      ;;
    -h|--help)
      echo "usage: sh scripts/install.sh [--prefix <dir>] [--no-bootstrap] [--test]"
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [ "$NO_BOOTSTRAP" -eq 1 ] && [ "$RUN_TESTS" -eq 1 ]; then
  echo "error: --test cannot be combined with --no-bootstrap" >&2
  exit 1
fi

UNAME_S=$(uname -s)
EXE_EXT=""
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*|*_NT-*) EXE_EXT=".exe" ;;
esac

. "$ROOT_DIR/scripts/toolchain.sh"
RELEASE_BIN="$OUT_DIR/pionc_release${EXE_EXT}"
mode=install
if [ "$NO_BOOTSTRAP" -eq 1 ]; then mode=no-bootstrap; fi
if ! PIONC_BIN=$(pion_select "$mode"); then
  if [ "$NO_BOOTSTRAP" -eq 1 ]; then
    echo "FAIL: no built pionc found in $OUT_DIR and --no-bootstrap was set" >&2
    exit 1
  fi
  echo "Bootstrapping pionc..."
  if [ "$EXE_EXT" = ".exe" ]; then
    # bootstrap.sh Stage 0 supports Darwin/Linux. The Windows release
    # bootstrap also performs the official stage 2 build and doctor check.
    sh "$ROOT_DIR/scripts/build-release.sh"
    PIONC_BIN="$RELEASE_BIN"
  else
    BS_ARGS="--no-bench"
    if [ "$RUN_TESTS" -eq 0 ]; then
      BS_ARGS="$BS_ARGS --no-tests"
    fi
    if [ "$UNAME_S" = Linux ]; then
      CC="${CC:-cc}" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli
      CC="${CC:-cc}" sh "$ROOT_DIR/scripts/build-prof-rt.sh" --out-dir "$OUT_DIR" --optional
      # shellcheck disable=SC2086
      PION_SKIP_RT_TEST=1 CC="${CC:-cc}" sh "$ROOT_DIR/scripts/bootstrap.sh" $BS_ARGS
    else
      # shellcheck disable=SC2086
      sh "$ROOT_DIR/scripts/bootstrap.sh" $BS_ARGS
      sh "$ROOT_DIR/scripts/build-prof-rt.sh" --out-dir "$OUT_DIR" --optional
    fi
    if [ "$RUN_TESTS" -eq 1 ]; then
      RAN_CORE_TESTS=1
    fi
    PIONC_BIN="$OUT_DIR/pionc2"
  fi
fi

if [ "$RUN_TESTS" -eq 1 ] && [ "$RAN_CORE_TESTS" -eq 0 ]; then
  sh "$ROOT_DIR/scripts/core-test.sh" "$PIONC_BIN"
  RAN_CORE_TESTS=1
fi

if [ -z "${PIONC:-}" ] && [ "$PIONC_BIN" != "$RELEASE_BIN" ]; then
  # What is installed is the release compiler, built by the one official entry from the
  # bootstrapped one (not the dev-built out/pionc2 itself): the same objects, hence the same
  # `cache_fp.front`, as scripts/build-release.sh and the published per-commit toolchains.
  sh "$ROOT_DIR/scripts/build-pionc-release.sh" "$PIONC_BIN" "$RELEASE_BIN"
  PIONC_BIN="$RELEASE_BIN"
fi

QBE_BIN="$OUT_DIR/qbe${EXE_EXT}"
[ -f "$QBE_BIN" ] || QBE_BIN="$OUT_DIR/qbe"
RT_LIB="$OUT_DIR/libpionrt.a"

for req in "$PIONC_BIN" "$QBE_BIN" "$RT_LIB" \
  "$ROOT_DIR/runtime/pion_wasm_rt.mjs" \
  "$ROOT_DIR/runtime/pion_wasm_rt_web.mjs" \
  "$ROOT_DIR/runtime/pion_rt.c" \
  "$ROOT_DIR/runtime/pion_math.c" \
  "$ROOT_DIR/runtime/pion_budget_stub.c" \
  "$ROOT_DIR/runtime/pion_rt.h" \
  "$ROOT_DIR/runtime/pion_prof.c" \
  "$ROOT_DIR/runtime/pion_prof.h"; do
  if [ ! -f "$req" ]; then
    echo "FAIL: missing required artifact: $req" >&2
    exit 1
  fi
done

mkdir -p "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/share/pion/runtime"
cp "$PIONC_BIN" "$PREFIX/bin/pionc${EXE_EXT}"
cp "$QBE_BIN" "$PREFIX/bin/qbe${EXE_EXT}"
chmod +x "$PREFIX/bin/pionc${EXE_EXT}" "$PREFIX/bin/qbe${EXE_EXT}"
cp "$RT_LIB" "$PREFIX/lib/libpionrt.a"
if [ -s "$OUT_DIR/libpionrt_simd.a" ]; then
  cp "$OUT_DIR/libpionrt_simd.a" "$PREFIX/lib/libpionrt_simd.a"
fi
# Never leave an older install's profiling runtime next to this compiler.
rm -f "$PREFIX/lib/libpionrt_prof.a"
if [ -s "$OUT_DIR/libpionrt_prof.a" ]; then
  cp "$OUT_DIR/libpionrt_prof.a" "$PREFIX/lib/libpionrt_prof.a"
fi
cp "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$PREFIX/share/pion/pion_wasm_rt.mjs"
cp "$ROOT_DIR/runtime/pion_wasm_rt_web.mjs" "$PREFIX/share/pion/pion_wasm_rt_web.mjs"
cp "$ROOT_DIR/runtime/pion_rt.c" "$PREFIX/share/pion/runtime/pion_rt.c"
cp "$ROOT_DIR/runtime/pion_math.c" "$PREFIX/share/pion/runtime/pion_math.c"
cp "$ROOT_DIR/runtime/pion_budget_stub.c" "$PREFIX/share/pion/runtime/pion_budget_stub.c"
if [ -f "$ROOT_DIR/runtime/pion_musl_x64_mem.c" ]; then
  cp "$ROOT_DIR/runtime/pion_musl_x64_mem.c" "$PREFIX/share/pion/runtime/pion_musl_x64_mem.c"
fi
cp "$ROOT_DIR/runtime/pion_rt.h" "$PREFIX/share/pion/runtime/pion_rt.h"
cp "$ROOT_DIR/runtime/pion_prof.c" "$PREFIX/share/pion/runtime/pion_prof.c"
cp "$ROOT_DIR/runtime/pion_prof.h" "$PREFIX/share/pion/runtime/pion_prof.h"
if [ -f "$ROOT_DIR/runtime/pion_simd.c" ]; then
  cp "$ROOT_DIR/runtime/pion_simd.c" "$PREFIX/share/pion/runtime/pion_simd.c"
fi
for _simd_src in pion_simd_strip.c pion_simd_f32.c pion_simd_bytes.c pion_simd_crc32.c pion_simd_crc32c.c pion_simd_blake3.c pion_simd_teddy.c pion_simd_csv.c; do
  if [ -f "$ROOT_DIR/runtime/$_simd_src" ]; then
    cp "$ROOT_DIR/runtime/$_simd_src" "$PREFIX/share/pion/runtime/$_simd_src"
  fi
done
# Standard library for `{ std = true }` dependencies (sources + csrc, no tests).
sh "$ROOT_DIR/scripts/stage-std.sh" "$ROOT_DIR/std" "$PREFIX/share/pion/std"

echo "Installed Pion toolchain to $PREFIX"
(
  unset PION_QBE PION_RT_LIB PION_WASM_RT PION_SRC PION_TARGET || true
  "$PREFIX/bin/pionc${EXE_EXT}" doctor
)
echo ""
echo "Add Pion to your PATH:"
echo "  export PATH=\"$PREFIX/bin:\$PATH\""
