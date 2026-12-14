#!/bin/sh
# Build the profiling runtime (SPEC.md §5.9): <out>/libpionrt_prof.a = pion_rt.c with
# -DPION_PROF=1 + pion_prof.c + pion_math.c (the libm wrappers, their own member), and <out>/libpionrt_cli_prof.a (the same plus <out>/pion_cli.o,
# when scripts/build-runtime.sh --cli left one there). One definition of its flags for
# scripts/build-release.sh (every release package carries it) and scripts/install.sh.
# Usage: sh scripts/build-prof-rt.sh --out-dir <dir> [--optional]
#   --optional  a failed build is a warning (`--profile` then builds it on demand), not an error
# Environment: CC (default cc; clang on macOS).
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR=""
OPTIONAL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir) OUT_DIR=$2; shift 2 ;;
    --optional) OPTIONAL=1; shift ;;
    *) echo "error: unknown option $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUT_DIR" ] || { echo "usage: sh scripts/build-prof-rt.sh --out-dir <dir> [--optional]" >&2; exit 2; }
mkdir -p "$OUT_DIR"

UNAME_S=$(uname -s)
UNAME_M=$(uname -m)
case "$UNAME_S" in
  Darwin)
    CC_BIN="${CC:-clang}"
    if [ -n "${MACOSX_DEPLOYMENT_TARGET:-}" ]; then
      MACOSX_DEPLOYMENT_TARGET=$(sh "$ROOT_DIR/scripts/macos-version.sh" "$UNAME_M")
      export MACOSX_DEPLOYMENT_TARGET
    fi
    ;;
  *) CC_BIN="${CC:-cc}" ;;
esac
FLAGS="-fno-omit-frame-pointer"
if "$CC_BIN" -mno-omit-leaf-frame-pointer -x c -c /dev/null -o /dev/null 2>/dev/null; then
  FLAGS="$FLAGS -mno-omit-leaf-frame-pointer"
fi
case "$UNAME_S:$UNAME_M" in
  Linux:aarch64|Linux:arm64) FLAGS="$FLAGS -mbranch-protection=none" ;;
esac
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*|*_NT-*) ;;
  *) FLAGS="$FLAGS -fPIC" ;;
esac

pion_ar() {
  if [ "$UNAME_S" = "Darwin" ]; then
    ZERO_AR_DATE=1 ar rcs "$@"
  else
    ar rcsD "$@"
  fi
}

# What a failed (optional) build leaves must not be an older build's archive.
rm -f "$OUT_DIR/libpionrt_prof.a" "$OUT_DIR/libpionrt_cli_prof.a" "$OUT_DIR/pion_rt_prof.o" "$OUT_DIR/pion_prof.o" "$OUT_DIR/pion_math_prof.o"
# shellcheck disable=SC2086
if "$CC_BIN" -std=c11 -O2 -ffp-contract=off -DPION_PROF=1 $FLAGS -Wall -Wextra -Werror \
     -c "$ROOT_DIR/runtime/pion_rt.c" -o "$OUT_DIR/pion_rt_prof.o" &&
   "$CC_BIN" -std=c11 -O2 -DPION_PROF=1 $FLAGS -Wall -Wextra -Werror \
     -c "$ROOT_DIR/runtime/pion_prof.c" -o "$OUT_DIR/pion_prof.o" &&
   "$CC_BIN" -std=c11 -O2 -ffp-contract=off -DPION_PROF=1 $FLAGS -Wall -Wextra -Werror \
     -c "$ROOT_DIR/runtime/pion_math.c" -o "$OUT_DIR/pion_math_prof.o"; then
  pion_ar "$OUT_DIR/libpionrt_prof.a" "$OUT_DIR/pion_rt_prof.o" "$OUT_DIR/pion_prof.o" "$OUT_DIR/pion_math_prof.o"
  if [ -f "$OUT_DIR/pion_cli.o" ]; then
    pion_ar "$OUT_DIR/libpionrt_cli_prof.a" "$OUT_DIR/pion_rt_prof.o" "$OUT_DIR/pion_prof.o" "$OUT_DIR/pion_math_prof.o" "$OUT_DIR/pion_cli.o"
  fi
elif [ "$OPTIONAL" -eq 1 ]; then
  echo "warning: optional libpionrt_prof.a build failed; --profile will build on demand" >&2
else
  echo "FAIL: libpionrt_prof.a build failed" >&2
  exit 1
fi
