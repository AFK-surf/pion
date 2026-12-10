#!/bin/sh
# Install the relocatable Pion toolchain to PREFIX (default: $HOME/.pion).
# Usage: sh scripts/install.sh [--prefix <dir>] [--no-bootstrap]
#   Installs the release compiler: bootstraps when out/ is missing or stale, then builds
#   out/pionc_release[.exe] from the bootstrapped compiler with scripts/build-pionc-release.sh
#   (the one official build of an installed or packaged pionc, so every official path has the
#   same `cache_fp.front`). --no-bootstrap does not bootstrap from the seed: it installs an
#   existing out/pionc_release[.exe], or builds it the same way from the newest bootstrapped
#   out/pionc* first. PIONC=<path> installs that compiler binary as it is (the caller's choice,
#   outside that promise).
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR="$ROOT_DIR/out"
PREFIX="${HOME:-/tmp}/.pion"
NO_BOOTSTRAP=0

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
    -h|--help)
      echo "usage: sh scripts/install.sh [--prefix <dir>] [--no-bootstrap]"
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 1
      ;;
  esac
done

UNAME_S=$(uname -s)
EXE_EXT=""
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*) EXE_EXT=".exe" ;;
esac

# The bootstrapped compiler (a dev build): the driver of the release build.
find_pionc() {
  if [ -n "${PIONC:-}" ]; then
    printf '%s' "$PIONC"
    return 0
  fi
  for cand in \
    "$OUT_DIR/pionc2${EXE_EXT}" \
    "$OUT_DIR/pionc_linux" \
    "$OUT_DIR/pionc_win.exe" \
    "$OUT_DIR/pionc${EXE_EXT}"; do
    if [ -f "$cand" ]; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

RELEASE_BIN="$OUT_DIR/pionc_release${EXE_EXT}"
NEED_BOOTSTRAP=0
PIONC_BIN=""
if ! PIONC_BIN=$(find_pionc); then
  if [ "$NO_BOOTSTRAP" -eq 1 ]; then
    if [ ! -f "$RELEASE_BIN" ]; then
      echo "FAIL: no built pionc found in $OUT_DIR and --no-bootstrap was set" >&2
      exit 1
    fi
  else
    NEED_BOOTSTRAP=1
  fi
elif [ "$NO_BOOTSTRAP" -eq 0 ]; then
  if _cur_rev="$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null)"; then
    _built_rev=""
    if [ -f "$OUT_DIR/.built-rev" ]; then
      _built_rev="$(tr -d ' \t\r\n' < "$OUT_DIR/.built-rev" 2>/dev/null || true)"
    fi
    _dirty="$(git -C "$ROOT_DIR" status --porcelain -- compiler runtime scripts 2>/dev/null || true)"
    if [ "$_built_rev" != "$_cur_rev" ]; then
      echo "Cached $PIONC_BIN is stale (built='${_built_rev:-unknown}', HEAD='$_cur_rev'); re-bootstrapping..."
      NEED_BOOTSTRAP=1
    elif [ -n "$_dirty" ]; then
      echo "Working tree has uncommitted changes in compiler/runtime/scripts; re-bootstrapping..."
      NEED_BOOTSTRAP=1
    fi
  fi
fi

if [ "$NEED_BOOTSTRAP" -eq 1 ]; then
  echo "Bootstrapping pionc..."
  if [ "$UNAME_S" = "Linux" ]; then
    mkdir -p "$OUT_DIR"
    CC_BIN="${CC:-cc}"
    CC="$CC_BIN" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli
    CC="$CC_BIN" sh "$ROOT_DIR/scripts/build-prof-rt.sh" --out-dir "$OUT_DIR" --optional
    PION_SKIP_RT_TEST=1 CC="$CC_BIN" sh "$ROOT_DIR/scripts/bootstrap.sh" --no-bench
  else
    sh "$ROOT_DIR/scripts/bootstrap.sh" --no-bench
    if [ "$EXE_EXT" = "" ]; then
      sh "$ROOT_DIR/scripts/build-prof-rt.sh" --out-dir "$OUT_DIR" --optional
    fi
  fi
  PIONC_BIN=$(find_pionc)
fi

if [ -n "${PIONC:-}" ]; then
  :  # installed as given
elif [ "$NO_BOOTSTRAP" -eq 1 ] && [ -f "$RELEASE_BIN" ]; then
  PIONC_BIN="$RELEASE_BIN"
else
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
cp "$ROOT_DIR/runtime/pion_rt.h" "$PREFIX/share/pion/runtime/pion_rt.h"
cp "$ROOT_DIR/runtime/pion_prof.c" "$PREFIX/share/pion/runtime/pion_prof.c"
cp "$ROOT_DIR/runtime/pion_prof.h" "$PREFIX/share/pion/runtime/pion_prof.h"
if [ -f "$ROOT_DIR/runtime/pion_simd.c" ]; then
  cp "$ROOT_DIR/runtime/pion_simd.c" "$PREFIX/share/pion/runtime/pion_simd.c"
fi
for _simd_src in pion_simd_strip.c pion_simd_f32.c; do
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
