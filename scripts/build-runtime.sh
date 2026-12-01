#!/bin/sh
# Single authoritative builder for libpionrt.a (+ optional libpionrt_cli.a).
# Encapsulates canonical per-platform optimization/size flags, symbol stripping,
# deterministic `ar` archiving (ZERO_AR_DATE=1 on Darwin, `ar rcsD` elsewhere),
# and the < 65,536 B (64 KB) runtime size gate across macOS ARM64, Linux
# x86_64/aarch64/riscv64, and Windows MSYS2/MinGW x86_64.
#
# Usage:
#   sh scripts/build-runtime.sh [OPTIONS] [<rt-lib-path>]
#
# Options:
#   --out-dir <dir>    Output directory for .o and .a files (default: <repo>/out)
#   --rt-lib <path>    Output path for libpionrt.a (default: <out-dir>/libpionrt.a)
#   --cli              Also build pion_cli.o and libpionrt_cli.a
#   --cli-lib <path>   Output path for libpionrt_cli.a (implies --cli; default: <out-dir>/libpionrt_cli.a)
#   --no-size-gate     Skip the < 65,536 B libpionrt.a size gate
#   --print-flags      Print resolved host C compiler flags for pion_rt.c and exit
#   -h, --help         Show this help
#
# Environment:
#   CC                 C compiler override (default: clang on Darwin, gcc on Windows, cc on Linux)
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
RT_DIR="$ROOT_DIR/runtime"

OUT_DIR=""
RT_LIB=""
CLI_LIB=""
BUILD_CLI=0
SIZE_GATE=1
PRINT_FLAGS=0

usage() {
  cat <<'EOF'
usage: sh scripts/build-runtime.sh [--out-dir <dir>] [--rt-lib <path>] [--cli] [--cli-lib <path>] [--no-size-gate] [--print-flags] [<rt-lib-path>]
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir)
      [ $# -ge 2 ] || { echo "error: --out-dir requires a directory" >&2; exit 2; }
      OUT_DIR="$2"
      shift 2
      ;;
    --out-dir=*)
      OUT_DIR="${1#--out-dir=}"
      shift
      ;;
    --rt-lib)
      [ $# -ge 2 ] || { echo "error: --rt-lib requires a path" >&2; exit 2; }
      RT_LIB="$2"
      shift 2
      ;;
    --rt-lib=*)
      RT_LIB="${1#--rt-lib=}"
      shift
      ;;
    --cli)
      BUILD_CLI=1
      shift
      ;;
    --cli-lib)
      [ $# -ge 2 ] || { echo "error: --cli-lib requires a path" >&2; exit 2; }
      CLI_LIB="$2"
      BUILD_CLI=1
      shift 2
      ;;
    --cli-lib=*)
      CLI_LIB="${1#--cli-lib=}"
      BUILD_CLI=1
      shift
      ;;
    --no-size-gate)
      SIZE_GATE=0
      shift
      ;;
    --print-flags)
      PRINT_FLAGS=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ -n "$RT_LIB" ]; then
        echo "error: unexpected extra argument: $1" >&2
        usage >&2
        exit 2
      fi
      RT_LIB="$1"
      shift
      ;;
  esac
done

UNAME_S="$(uname -s)"
UNAME_M="$(uname -m)"

STRIP_MODE="elf"
RT_PROBE_FLAGS=""
case "$UNAME_S:$UNAME_M" in
  Darwin:*)
    CC="${CC:-clang}"
    RT_FLAGS="-std=c11 -O2 -fno-asynchronous-unwind-tables"
    RT_PROBE_FLAGS="-mno-outline -fno-jump-tables"
    STRIP_MODE="darwin"
    ;;
  Linux:aarch64|Linux:arm64)
    CC="${CC:-cc}"
    RT_FLAGS="-std=c11 -Os -mbranch-protection=none -fno-stack-protector -fPIC -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    RT_PROBE_FLAGS="-fno-semantic-interposition -fno-jump-tables"
    STRIP_MODE="elf"
    ;;
  Linux:*)
    CC="${CC:-cc}"
    RT_FLAGS="-std=c11 -O2 -fPIC -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    RT_PROBE_FLAGS="-fno-semantic-interposition -fno-jump-tables -falign-functions=1 -falign-jumps=1 -falign-loops=1"
    STRIP_MODE="elf"
    ;;
  MINGW*:*|MSYS*:*|CYGWIN*:*)
    CC="${CC:-gcc}"
    RT_FLAGS="-std=c11 -O2 -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    RT_PROBE_FLAGS=""
    STRIP_MODE="none"
    ;;
  *)
    CC="${CC:-cc}"
    RT_FLAGS="-std=c11 -O2 -fPIC -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    RT_PROBE_FLAGS=""
    STRIP_MODE="elf"
    ;;
esac

for _rt_flag in $RT_PROBE_FLAGS; do
  if printf 'int x;\n' | "$CC" -Werror "$_rt_flag" -x c -c - -o /dev/null 2>/dev/null; then
    RT_FLAGS="$RT_FLAGS $_rt_flag"
  fi
done

if [ "$PRINT_FLAGS" -eq 1 ]; then
  printf '%s\n' "$RT_FLAGS"
  exit 0
fi

TMP_OBJ_DIR=""
RT_LIB_TMP=""
CLI_LIB_TMP=""
cleanup() {
  if [ -n "$TMP_OBJ_DIR" ]; then
    rm -rf "$TMP_OBJ_DIR"
  fi
  if [ -n "$RT_LIB_TMP" ]; then
    rm -f "$RT_LIB_TMP"
  fi
  if [ -n "$CLI_LIB_TMP" ]; then
    rm -f "$CLI_LIB_TMP"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -n "$OUT_DIR" ]; then
  mkdir -p "$OUT_DIR"
  OBJ_DIR="$OUT_DIR"
  [ -n "$RT_LIB" ] || RT_LIB="$OUT_DIR/libpionrt.a"
  [ -n "$CLI_LIB" ] || CLI_LIB="$OUT_DIR/libpionrt_cli.a"
elif [ -n "$RT_LIB" ] || [ -n "$CLI_LIB" ]; then
  # Custom archive path without --out-dir: keep the Pion source tree untouched.
  TMP_OBJ_DIR="$(mktemp -d)"
  OBJ_DIR="$TMP_OBJ_DIR"
  if [ -z "$RT_LIB" ]; then
    RT_LIB="$(dirname -- "$CLI_LIB")/libpionrt.a"
  fi
  if [ -z "$CLI_LIB" ]; then
    CLI_LIB="$(dirname -- "$RT_LIB")/libpionrt_cli.a"
  fi
else
  OUT_DIR="$ROOT_DIR/out"
  mkdir -p "$OUT_DIR"
  OBJ_DIR="$OUT_DIR"
  RT_LIB="$OUT_DIR/libpionrt.a"
  CLI_LIB="$OUT_DIR/libpionrt_cli.a"
fi

mkdir -p "$(dirname -- "$RT_LIB")"
if [ "$BUILD_CLI" -eq 1 ]; then
  mkdir -p "$(dirname -- "$CLI_LIB")"
fi

pion_ar() {
  if [ "$UNAME_S" = "Darwin" ]; then
    ZERO_AR_DATE=1 ar rcs "$@"
  else
    ar rcsD "$@"
  fi
}

RT_OBJ="$OBJ_DIR/pion_rt.o"
# shellcheck disable=SC2086
"$CC" $RT_FLAGS -Wall -Wextra -Werror -c "$RT_DIR/pion_rt.c" -o "$RT_OBJ"

if [ "$STRIP_MODE" = "darwin" ] && command -v strip >/dev/null 2>&1; then
  strip -x "$RT_OBJ"
elif [ "$STRIP_MODE" = "elf" ] && command -v strip >/dev/null 2>&1; then
  strip --strip-unneeded "$RT_OBJ"
fi

RT_LIB_TMP="${RT_LIB}.tmp.$$"
rm -f "$RT_LIB_TMP"
pion_ar "$RT_LIB_TMP" "$RT_OBJ"
mv -f "$RT_LIB_TMP" "$RT_LIB"
RT_LIB_TMP=""

LIB_SIZE="$(wc -c < "$RT_LIB" | tr -d ' ')"
echo "libpionrt.a (${UNAME_S}/${UNAME_M}): ${LIB_SIZE} bytes"
if [ "$SIZE_GATE" -eq 1 ] && [ "$LIB_SIZE" -ge 65536 ]; then
  echo "FAIL: libpionrt.a (${LIB_SIZE} bytes) exceeds 64 KB budget (65536 bytes)" >&2
  exit 1
fi

if [ "$BUILD_CLI" -eq 1 ]; then
  CLI_OBJ="$OBJ_DIR/pion_cli.o"
  # shellcheck disable=SC2086
  "$CC" $RT_FLAGS -Wall -Wextra -Werror -c "$RT_DIR/pion_cli.c" -o "$CLI_OBJ"
  CLI_LIB_TMP="${CLI_LIB}.tmp.$$"
  rm -f "$CLI_LIB_TMP"
  pion_ar "$CLI_LIB_TMP" "$RT_OBJ" "$CLI_OBJ"
  mv -f "$CLI_LIB_TMP" "$CLI_LIB"
  CLI_LIB_TMP=""
fi
