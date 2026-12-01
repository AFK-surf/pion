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
HAS_OUT_DIR=0
HAS_RT_LIB=0
HAS_CLI_LIB=0
BUILD_CLI=0
SIZE_GATE=1
PRINT_FLAGS=0

usage() {
  cat <<'EOF'
usage: sh scripts/build-runtime.sh [--out-dir <dir>] [--rt-lib <path>] [--cli] [--cli-lib <path>] [--no-size-gate] [--print-flags] [<rt-lib-path>]
EOF
}

require_nonempty_arg() {
  _opt="$1"
  _val="$2"
  if [ -z "$_val" ]; then
    echo "error: $_opt must not be empty" >&2
    exit 2
  fi
}

validate_output_file_arg() {
  _opt="$1"
  _val="$2"
  require_nonempty_arg "$_opt" "$_val"
  case "$_val" in
    */|.|..|*/.|*/..)
      echo "error: $_opt must point to a file, not a directory: $_val" >&2
      exit 2
      ;;
  esac
  if [ -d "$_val" ]; then
    echo "error: $_opt points to an existing directory: $_val" >&2
    exit 2
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir)
      [ $# -ge 2 ] || { echo "error: --out-dir requires a directory" >&2; exit 2; }
      require_nonempty_arg "--out-dir" "$2"
      OUT_DIR="$2"
      HAS_OUT_DIR=1
      shift 2
      ;;
    --out-dir=*)
      _v="${1#--out-dir=}"
      require_nonempty_arg "--out-dir" "$_v"
      OUT_DIR="$_v"
      HAS_OUT_DIR=1
      shift
      ;;
    --rt-lib)
      [ $# -ge 2 ] || { echo "error: --rt-lib requires a path" >&2; exit 2; }
      require_nonempty_arg "--rt-lib" "$2"
      RT_LIB="$2"
      HAS_RT_LIB=1
      shift 2
      ;;
    --rt-lib=*)
      _v="${1#--rt-lib=}"
      require_nonempty_arg "--rt-lib" "$_v"
      RT_LIB="$_v"
      HAS_RT_LIB=1
      shift
      ;;
    --cli)
      BUILD_CLI=1
      shift
      ;;
    --cli-lib)
      [ $# -ge 2 ] || { echo "error: --cli-lib requires a path" >&2; exit 2; }
      require_nonempty_arg "--cli-lib" "$2"
      CLI_LIB="$2"
      HAS_CLI_LIB=1
      BUILD_CLI=1
      shift 2
      ;;
    --cli-lib=*)
      _v="${1#--cli-lib=}"
      require_nonempty_arg "--cli-lib" "$_v"
      CLI_LIB="$_v"
      HAS_CLI_LIB=1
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
      require_nonempty_arg "output path" "$1"
      if [ "$HAS_RT_LIB" -eq 1 ]; then
        echo "error: unexpected extra argument: $1" >&2
        usage >&2
        exit 2
      fi
      RT_LIB="$1"
      HAS_RT_LIB=1
      shift
      ;;
  esac
done

UNAME_S="$(uname -s)"
UNAME_M="$(uname -m)"

STRIP_MODE="elf"
RT_PROBE_FLAGS=""
CASE_INSENSITIVE_FS=0
case "$UNAME_S:$UNAME_M" in
  Darwin:*)
    CC="${CC:-clang}"
    RT_FLAGS="-std=c11 -O2 -fno-asynchronous-unwind-tables"
    RT_PROBE_FLAGS="-mno-outline -fno-jump-tables"
    STRIP_MODE="darwin"
    CASE_INSENSITIVE_FS=1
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
    CASE_INSENSITIVE_FS=1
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

PUBLISH_OBJ_DIR=""
if [ "$HAS_OUT_DIR" -eq 1 ]; then
  if [ -e "$OUT_DIR" ] && [ ! -d "$OUT_DIR" ]; then
    echo "error: --out-dir exists and is not a directory: $OUT_DIR" >&2
    exit 2
  fi
  PUBLISH_OBJ_DIR="$OUT_DIR"
  [ "$HAS_RT_LIB" -eq 1 ] || RT_LIB="$OUT_DIR/libpionrt.a"
  [ "$HAS_CLI_LIB" -eq 1 ] || CLI_LIB="$OUT_DIR/libpionrt_cli.a"
elif [ "$HAS_RT_LIB" -eq 1 ] || [ "$HAS_CLI_LIB" -eq 1 ]; then
  # Custom archive path without --out-dir: keep the Pion source tree untouched.
  if [ "$HAS_RT_LIB" -eq 0 ]; then
    RT_LIB="$(dirname -- "$CLI_LIB")/libpionrt.a"
  fi
  if [ "$HAS_CLI_LIB" -eq 0 ]; then
    CLI_LIB="$(dirname -- "$RT_LIB")/libpionrt_cli.a"
  fi
else
  OUT_DIR="$ROOT_DIR/out"
  PUBLISH_OBJ_DIR="$OUT_DIR"
  RT_LIB="$OUT_DIR/libpionrt.a"
  CLI_LIB="$OUT_DIR/libpionrt_cli.a"
fi

validate_output_file_arg "--rt-lib" "$RT_LIB"
if [ "$BUILD_CLI" -eq 1 ]; then
  validate_output_file_arg "--cli-lib" "$CLI_LIB"
fi

RT_OBJ_OUT=""
CLI_OBJ_OUT=""
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  RT_OBJ_OUT="$PUBLISH_OBJ_DIR/pion_rt.o"
  validate_output_file_arg "pion_rt.o" "$RT_OBJ_OUT"
  if [ "$BUILD_CLI" -eq 1 ]; then
    CLI_OBJ_OUT="$PUBLISH_OBJ_DIR/pion_cli.o"
    validate_output_file_arg "pion_cli.o" "$CLI_OBJ_OUT"
  fi
fi

# Create parent directories and re-validate every final output target so
# parent/child overlaps (e.g. --rt-lib sub --cli-lib sub/b.a) fail before compiling.
mkdir -p "$(dirname -- "$RT_LIB")"
if [ "$BUILD_CLI" -eq 1 ]; then
  mkdir -p "$(dirname -- "$CLI_LIB")"
fi
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  mkdir -p "$PUBLISH_OBJ_DIR"
fi

validate_output_file_arg "--rt-lib" "$RT_LIB"
if [ "$BUILD_CLI" -eq 1 ]; then
  validate_output_file_arg "--cli-lib" "$CLI_LIB"
fi
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  validate_output_file_arg "pion_rt.o" "$RT_OBJ_OUT"
  if [ "$BUILD_CLI" -eq 1 ]; then
    validate_output_file_arg "pion_cli.o" "$CLI_OBJ_OUT"
  fi
fi

canon_target_key() {
  _p="$1"
  _d="$(CDPATH= cd -P -- "$(dirname -- "$_p")" && pwd -P)"
  _b="$(basename -- "$_p")"
  if [ "$CASE_INSENSITIVE_FS" -eq 1 ]; then
    _b="$(printf '%s' "$_b" | tr '[:upper:]' '[:lower:]')"
  fi
  printf '%s/%s' "$_d" "$_b"
}

check_distinct_pair() {
  _n1="$1"
  _p1="$2"
  _k1="$3"
  _n2="$4"
  _p2="$5"
  _k2="$6"
  if [ "$_k1" = "$_k2" ] || { [ -e "$_p1" ] && [ -e "$_p2" ] && [ "$_p1" -ef "$_p2" ]; }; then
    echo "error: $_n1 and $_n2 resolve to the same destination: $_p1 / $_p2" >&2
    exit 2
  fi
}

KEY_RT="$(canon_target_key "$RT_LIB")"
KEY_CLI=""
KEY_RTO=""
KEY_CLIO=""
if [ "$BUILD_CLI" -eq 1 ]; then
  KEY_CLI="$(canon_target_key "$CLI_LIB")"
  check_distinct_pair "--rt-lib" "$RT_LIB" "$KEY_RT" "--cli-lib" "$CLI_LIB" "$KEY_CLI"
fi
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  KEY_RTO="$(canon_target_key "$RT_OBJ_OUT")"
  check_distinct_pair "--rt-lib" "$RT_LIB" "$KEY_RT" "pion_rt.o" "$RT_OBJ_OUT" "$KEY_RTO"
  if [ "$BUILD_CLI" -eq 1 ]; then
    KEY_CLIO="$(canon_target_key "$CLI_OBJ_OUT")"
    check_distinct_pair "--cli-lib" "$CLI_LIB" "$KEY_CLI" "pion_rt.o" "$RT_OBJ_OUT" "$KEY_RTO"
    check_distinct_pair "--rt-lib" "$RT_LIB" "$KEY_RT" "pion_cli.o" "$CLI_OBJ_OUT" "$KEY_CLIO"
    check_distinct_pair "--cli-lib" "$CLI_LIB" "$KEY_CLI" "pion_cli.o" "$CLI_OBJ_OUT" "$KEY_CLIO"
  fi
fi

# Always compile and archive inside a private per-invocation temp directory so
# concurrent builds sharing --out-dir never clobber each other's .o inputs, and
# no destination file is modified until every compile and the size gate pass.
WORK_DIR="$(mktemp -d)"
RT_LIB_TMP=""
CLI_LIB_TMP=""
RT_OBJ_TMP=""
CLI_OBJ_TMP=""
cleanup() {
  rm -rf "$WORK_DIR"
  [ -z "$RT_LIB_TMP" ] || rm -f "$RT_LIB_TMP"
  [ -z "$CLI_LIB_TMP" ] || rm -f "$CLI_LIB_TMP"
  [ -z "$RT_OBJ_TMP" ] || rm -f "$RT_OBJ_TMP"
  [ -z "$CLI_OBJ_TMP" ] || rm -f "$CLI_OBJ_TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pion_ar() {
  if [ "$UNAME_S" = "Darwin" ]; then
    ZERO_AR_DATE=1 ar rcs "$@"
  else
    ar rcsD "$@"
  fi
}

RT_OBJ="$WORK_DIR/pion_rt.o"
# shellcheck disable=SC2086
"$CC" $RT_FLAGS -Wall -Wextra -Werror -c "$RT_DIR/pion_rt.c" -o "$RT_OBJ"

if [ "$STRIP_MODE" = "darwin" ] && command -v strip >/dev/null 2>&1; then
  strip -x "$RT_OBJ"
elif [ "$STRIP_MODE" = "elf" ] && command -v strip >/dev/null 2>&1; then
  strip --strip-unneeded "$RT_OBJ"
fi

# Normalize archive member permissions inside private 0700 WORK_DIR so Darwin `ar`
# headers are deterministic regardless of the caller's umask, while output files
# still respect the caller's umask.
chmod 0644 "$RT_OBJ"

RT_LIB_TMP="${RT_LIB}.rt.tmp.$$"
rm -f "$RT_LIB_TMP"
pion_ar "$RT_LIB_TMP" "$RT_OBJ"

LIB_SIZE="$(wc -c < "$RT_LIB_TMP" | tr -d ' ')"
echo "libpionrt.a (${UNAME_S}/${UNAME_M}): ${LIB_SIZE} bytes"
if [ "$SIZE_GATE" -eq 1 ] && [ "$LIB_SIZE" -ge 65536 ]; then
  echo "FAIL: libpionrt.a (${LIB_SIZE} bytes) exceeds 64 KB budget (65536 bytes)" >&2
  exit 1
fi

CLI_OBJ=""
if [ "$BUILD_CLI" -eq 1 ]; then
  CLI_OBJ="$WORK_DIR/pion_cli.o"
  # shellcheck disable=SC2086
  "$CC" $RT_FLAGS -Wall -Wextra -Werror -c "$RT_DIR/pion_cli.c" -o "$CLI_OBJ"
  chmod 0644 "$CLI_OBJ"
  CLI_LIB_TMP="${CLI_LIB}.cli.tmp.$$"
  rm -f "$CLI_LIB_TMP"
  pion_ar "$CLI_LIB_TMP" "$RT_OBJ" "$CLI_OBJ"
fi

# Stage loose .o files for --out-dir callers before atomic publication.
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  RT_OBJ_TMP="$PUBLISH_OBJ_DIR/pion_rt.o.rto.tmp.$$"
  cat "$RT_OBJ" > "$RT_OBJ_TMP"
  if [ "$BUILD_CLI" -eq 1 ]; then
    CLI_OBJ_TMP="$PUBLISH_OBJ_DIR/pion_cli.o.clio.tmp.$$"
    cat "$CLI_OBJ" > "$CLI_OBJ_TMP"
  fi
fi

# All compiles and gates passed: atomically publish outputs.
mv -f "$RT_LIB_TMP" "$RT_LIB"
RT_LIB_TMP=""
if [ "$BUILD_CLI" -eq 1 ]; then
  mv -f "$CLI_LIB_TMP" "$CLI_LIB"
  CLI_LIB_TMP=""
fi
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  mv -f "$RT_OBJ_TMP" "$RT_OBJ_OUT"
  RT_OBJ_TMP=""
  if [ "$BUILD_CLI" -eq 1 ]; then
    mv -f "$CLI_OBJ_TMP" "$CLI_OBJ_OUT"
    CLI_OBJ_TMP=""
  fi
fi
