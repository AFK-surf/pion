#!/bin/sh
# Single authoritative builder for libpionrt.a (+ optional libpionrt_cli.a, libpionrt_simd.a).
# Encapsulates canonical per-platform optimization/size flags, symbol stripping,
# deterministic `ar` archiving (ZERO_AR_DATE=1 on Darwin, `ar rcsD` elsewhere),
# and the runtime size gate (the code + read-only data of pion_rt.o + pion_io.o + pion_math.o
# against its per-platform ceiling in benchmarks/example-size.tsv,
# scripts/check-example-size.sh)
# across macOS ARM64, Linux x86_64/aarch64/riscv64, and Windows MSYS2/MinGW
# x86_64 / ARM64. ELF and COFF objects put every function in its own section
# (-ffunction-sections; ELF also -fdata-sections) so a program links only the
# runtime functions it reaches; Mach-O dead-strips per symbol already.
#
# Usage:
#   sh scripts/build-runtime.sh [OPTIONS] [<rt-lib-path>]
#
# Options:
#   --out-dir <dir>    Output directory for .o and .a files (default: <repo>/out)
#   --rt-lib <path>    Output path for libpionrt.a (default: <out-dir>/libpionrt.a)
#   --cli              Also build pion_cli.o and libpionrt_cli.a (pion_rt.o + pion_io.o + pion_math.o +
#                      pion_cli.o + the SIMD members, so it links `pionc` on its own)
#   --cli-lib <path>   Output path for libpionrt_cli.a (implies --cli; default: <out-dir>/libpionrt_cli.a)
#   --simd             Also build pion_simd.o and libpionrt_simd.a (auto-enabled with --out-dir/default out/)
#   --simd-lib <path>  Output path for libpionrt_simd.a (implies --simd; default: <out-dir>/libpionrt_simd.a)
#   --no-size-gate     Skip the runtime code + read-only data ceiling check
#   --print-flags      Print resolved host C compiler flags for pion_rt.c and exit
#   --target <t>       With --print-flags: the flags for Pion target <t> (amd64_sysv, arm64,
#                      rv64, amd64_win, arm64_win, arm64_apple, amd64_apple) instead of the
#                      host, probed with $CC (which must compile for <t>). `pionc` builds
#                      cross-target runtimes with this same table (drv_rt_target_cflags in
#                      compiler/src/cli/cross.pion); tests/e2e/cross_toolchain diffs the two.
#   -h, --help         Show this help
#
# Environment:
#   CC                    C compiler override (default: clang on Darwin, gcc (else clang) on Windows, cc on Linux)
#   PION_EMBED_GIT_REV    Set to 1 to embed a clean Git revision in the CLI for release packaging
#   PION_RT_EXTRA_CFLAGS  Optional extra C compiler flags appended after canonical RT_FLAGS
#                         (whitespace-split with globbing disabled; quotes inside the value do not
#                         escape spaces). Example:
#                           PION_RT_EXTRA_CFLAGS='-DPION_RT_ALLOC_HEADER="alloc.h" -DPION_RT_MALLOC=my_malloc ...'
set -eu

# Exit 0 means every output was written: callers use them right away. A run that
# ends with 0 anywhere else (seen on Windows ARM64: no output, no archive) fails
# here and names the step it was in. A shell that dies without running its EXIT
# trap is caught by the caller (scripts/need-built.sh).
DONE=0
WORK_DIR=""
_probe_dir=""
RT_LIB_TMP=""
CLI_LIB_TMP=""
SIMD_LIB_TMP=""
RT_OBJ_TMP=""
IO_OBJ_TMP=""
CLI_OBJ_TMP=""
SIMD_OBJ_TMP=""
CLAIM_RT=""
CLAIM_CLI=""
CLAIM_SIMD=""
CLAIM_RTO=""
CLAIM_IOO=""
CLAIM_CLIO=""
CLAIM_SIMDO=""
cleanup() {
  _exit_rc=$?
  if [ "$_exit_rc" -eq 0 ] && [ "$DONE" -ne 1 ]; then
    echo "FAIL: build-runtime.sh stopped with exit status 0 before it was done (step: $STEP)" >&2
    _exit_rc=1
  fi
  # Drain outstanding compiler drivers (and their children) before removing
  # their outputs, including on interruption during launch or wait.
  trap '' INT TERM
  wait || true
  [ -z "$_probe_dir" ] || rm -rf "$_probe_dir"
  [ -z "$WORK_DIR" ] || rm -rf "$WORK_DIR"
  [ -z "$CLAIM_RT" ] || rmdir "$CLAIM_RT" 2>/dev/null || true
  [ -z "$CLAIM_CLI" ] || rmdir "$CLAIM_CLI" 2>/dev/null || true
  [ -z "$CLAIM_SIMD" ] || rmdir "$CLAIM_SIMD" 2>/dev/null || true
  [ -z "$CLAIM_RTO" ] || rmdir "$CLAIM_RTO" 2>/dev/null || true
  [ -z "$CLAIM_IOO" ] || rmdir "$CLAIM_IOO" 2>/dev/null || true
  [ -z "$CLAIM_CLIO" ] || rmdir "$CLAIM_CLIO" 2>/dev/null || true
  [ -z "$CLAIM_SIMDO" ] || rmdir "$CLAIM_SIMDO" 2>/dev/null || true
  [ -z "$RT_LIB_TMP" ] || rm -f "$RT_LIB_TMP"
  [ -z "$CLI_LIB_TMP" ] || rm -f "$CLI_LIB_TMP"
  [ -z "$SIMD_LIB_TMP" ] || rm -f "$SIMD_LIB_TMP"
  [ -z "$RT_OBJ_TMP" ] || rm -f "$RT_OBJ_TMP"
  [ -z "$IO_OBJ_TMP" ] || rm -f "$IO_OBJ_TMP"
  [ -z "$CLI_OBJ_TMP" ] || rm -f "$CLI_OBJ_TMP"
  [ -z "$SIMD_OBJ_TMP" ] || rm -f "$SIMD_OBJ_TMP"
  exit "$_exit_rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
STEP="reading the arguments"

# cctools can leave uninitialized bytes after the last referenced symbol
# even with ZERO_AR_DATE. Share one pass over the finished, private archives
# with build-prof-rt.sh, before either builder publishes its outputs.
# Keep in sync with drv_ar_zero_symdef_slack in compiler/src/cli/native_link.pion.
zero_symdef_padding() {
  python3 -S - "$@" <<'PY'
import sys

for path in sys.argv[1:]:
    if not path:
        continue
    with open(path, "r+b") as f:
        header = f.read(68)
        if header[:8] != b"!<arch>\n":
            sys.exit(f"invalid archive magic in {path}")
        name = header[8:24].rstrip()
        if name == b"/":  # GNU index
            continue
        size = int(header[56:66])
        if name.startswith(b"#1/"):
            name = f.read(int(name[3:])).rstrip(b"\0")
        if name not in (b"__.SYMDEF", b"__.SYMDEF SORTED", b"__.SYMDEF_64", b"__.SYMDEF_64 SORTED"):
            continue
        width = 8 if b"_64" in name else 4
        start = f.tell()
        index = f.read(68 + size - start)

        def word(pos):
            return int.from_bytes(index[pos:pos + width], "little")

        table = width + word(0)
        strings = table + width
        end = strings + word(table)
        if end > len(index) or (table - width) % (2 * width):
            sys.exit(f"invalid archive index in {path}")
        # ranlib entries are sorted by symbol, not by string offset.
        last = max((word(i) for i in range(width, table, 2 * width)), default=None)
        used = strings if last is None else index.index(b"\0", strings + last, end) + 1
        if any(index[used:]):
            f.seek(start + used)
            f.write(bytes(len(index) - used))
PY
}

if [ "${1:-}" = --zero-symdef-padding ]; then
  shift
  STEP="clearing archive index padding"
  zero_symdef_padding "$@"
  DONE=1
  exit 0
fi

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
RT_DIR="$ROOT_DIR/runtime"

OUT_DIR=""
RT_LIB=""
CLI_LIB=""
SIMD_LIB=""
HAS_OUT_DIR=0
HAS_RT_LIB=0
HAS_CLI_LIB=0
HAS_SIMD_LIB=0
BUILD_CLI=0
BUILD_SIMD=0
SIZE_GATE=1
PRINT_FLAGS=0

usage() {
  cat <<'EOF'
usage: sh scripts/build-runtime.sh [--out-dir <dir>] [--rt-lib <path>] [--cli] [--cli-lib <path>] [--simd] [--simd-lib <path>] [--no-size-gate] [--print-flags [--target <t>]] [<rt-lib-path>]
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
    --simd)
      BUILD_SIMD=1
      shift
      ;;
    --simd-lib)
      [ $# -ge 2 ] || { echo "error: --simd-lib requires a path" >&2; exit 2; }
      require_nonempty_arg "--simd-lib" "$2"
      SIMD_LIB="$2"
      HAS_SIMD_LIB=1
      BUILD_SIMD=1
      shift 2
      ;;
    --simd-lib=*)
      _v="${1#--simd-lib=}"
      require_nonempty_arg "--simd-lib" "$_v"
      SIMD_LIB="$_v"
      HAS_SIMD_LIB=1
      BUILD_SIMD=1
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
    --target)
      [ $# -ge 2 ] || { echo "error: --target requires a Pion target" >&2; exit 2; }
      PION_RT_TARGET="$2"
      shift 2
      ;;
    --target=*)
      PION_RT_TARGET="${1#--target=}"
      shift
      ;;
    -h|--help)
      usage
      DONE=1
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

STEP="choosing the compiler flags"
UNAME_S="$(uname -s)"
UNAME_M="$(uname -m)"
# --target selects the platform case below by Pion target instead of the host.
PION_RT_WIN_ARCH=""
if [ -n "${PION_RT_TARGET:-}" ]; then
  if [ "$PRINT_FLAGS" -ne 1 ]; then
    echo "error: --target is only supported with --print-flags (pionc builds cross-target runtimes itself)" >&2
    exit 2
  fi
  case "$PION_RT_TARGET" in
    amd64_sysv) UNAME_S="Linux"; UNAME_M="x86_64" ;;
    arm64) UNAME_S="Linux"; UNAME_M="aarch64" ;;
    rv64) UNAME_S="Linux"; UNAME_M="riscv64" ;;
    amd64_win) UNAME_S="MINGW64_NT"; UNAME_M="x86_64"; PION_RT_WIN_ARCH="x86_64" ;;
    arm64_win) UNAME_S="MINGW64_NT"; UNAME_M="aarch64"; PION_RT_WIN_ARCH="aarch64" ;;
    arm64_apple) UNAME_S="Darwin"; UNAME_M="arm64" ;;
    amd64_apple) UNAME_S="Darwin"; UNAME_M="x86_64" ;;
    *) echo "error: unsupported --target: $PION_RT_TARGET" >&2; exit 2 ;;
  esac
fi

STRIP_MODE="elf"
RT_PROBE_FLAGS=""
AR_FORMAT=""
case "$UNAME_S:$UNAME_M" in
  Darwin:*)
    CC="${CC:-clang}"
    # -Os like Linux ARM64 / Windows ARM64: Apple Clang -O2 over-expands ~15
    # runtime functions (pion_map_set, pion_rc_mask, pion_str_split, ...) by
    # ~0.4 KB without hot-path gains; default stack protection stays on.
    RT_FLAGS="-std=c11 -Os -fno-asynchronous-unwind-tables"
    _mac_ver=$(sh "$ROOT_DIR/scripts/macos-version.sh" "$UNAME_M")
    # Normalize MACOSX_DEPLOYMENT_TARGET in the child environment too so raw
    # whitespace/newlines in the caller env never break clang flag probes.
    MACOSX_DEPLOYMENT_TARGET="$_mac_ver"
    export MACOSX_DEPLOYMENT_TARGET
    RT_FLAGS="$RT_FLAGS -mmacosx-version-min=$_mac_ver"
    RT_PROBE_FLAGS="-fno-jump-tables"
    # Apple Clang enables cold-code splitting by default, outlining 15 tiny
    # `pion_die` tail stubs plus 4 larger cold blocks into `.cold.*` local
    # Mach-O symbols (~0.9 KB on Xcode 16.4 / ~1.2 KB on Clang 21 of symbol/
    # reloc/prologue overhead) with no measurable hot-path regression. Probe
    # with `-Xclang` so non-Apple compilers skip it cleanly.
    if printf 'int x;\n' | "$CC" -Werror -Xclang -fno-split-cold-code -x c -c - -o /dev/null 2>/dev/null; then
      RT_FLAGS="$RT_FLAGS -Xclang -fno-split-cold-code"
    fi
    STRIP_MODE="darwin"
    ;;
  Linux:aarch64|Linux:arm64)
    CC="${CC:-cc}"
    RT_FLAGS="-std=c11 -Os -mbranch-protection=none -fno-stack-protector -fomit-frame-pointer -fPIC -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    RT_PROBE_FLAGS="-fno-semantic-interposition -fno-jump-tables -falign-functions=1 -falign-jumps=1 -falign-loops=1"
    STRIP_MODE="elf"
    ;;
  Linux:x86_64|Linux:amd64)
    CC="${CC:-cc}"
    RT_FLAGS="-std=c11 -O2 -fPIC -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    # -march=x86-64 is probed so GCC 15 (Ubuntu 26.04 default x86-64-v3) stays on
    # baseline x86-64 while `zig cc` (which splits -march=x86-64 at '-') skips it.
    # -mtls-dialect=gnu2 (TLSDESC) matches Linux ARM64 default for tls_state and
    # musl targets: executables relax TLS reads to %fs:offset at link time with
    # zero register clobbers. On glibc x86_64/aarch64, default PION_TID_IE=1 uses
    # initial-exec for t_pion_tid (marking DSOs DF_STATIC_TLS, reserving the
    # module's ~140 B TLS block from glibc static TLS surplus on dlopen without
    # dynamic fallback); embedders needing unbounded dlopen dynamic TLS fallback
    # can rebuild with PION_RT_EXTRA_CFLAGS=-DPION_TID_IE=0 (on x86_64, TLSDESC
    # dynamic TLS fallback requires glibc >= 2.39, fixing BZ#31372).
    # -fcf-protection=none drops the endbr64 that Ubuntu's GCC adds to every
    # function (~1 KB): QBE objects carry no IBT/SHSTK GNU property, so a linked
    # Pion executable never runs with CET enabled and the markers are dead bytes.
    RT_PROBE_FLAGS="-march=x86-64 -fno-semantic-interposition -fno-jump-tables -falign-functions=1 -falign-jumps=1 -falign-loops=1 -mtls-dialect=gnu2 -fcf-protection=none"
    STRIP_MODE="elf"
    ;;
  Linux:*)
    CC="${CC:-cc}"
    RT_FLAGS="-std=c11 -O2 -fPIC -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    RT_PROBE_FLAGS="-fno-semantic-interposition -fno-jump-tables -falign-functions=1 -falign-jumps=1 -falign-loops=1"
    STRIP_MODE="elf"
    ;;
  MINGW*:*|MSYS*:*|CYGWIN*:*|*_NT-*:*)
    # Windows ARM64 (MSYS2 CLANGARM64, llvm-mingw) has no GCC: Clang only.
    if [ -z "${CC:-}" ]; then
      if command -v gcc >/dev/null 2>&1; then CC="gcc"; else CC="clang"; fi
    fi
    RT_FLAGS="-std=c11 -O2 -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    RT_PROBE_FLAGS="-fno-jump-tables -falign-functions=1 -falign-jumps=1 -falign-loops=1"
    STRIP_MODE="coff"
    # MSYS2's own runtime is x86_64 (emulated on ARM64 hosts): `uname -m`
    # cannot tell, the toolchain in use decides (scripts/win-arch.sh).
    . "$ROOT_DIR/scripts/win-arch.sh"
    case "${PION_RT_WIN_ARCH:-$(pion_win_arch "$CC")}" in
      aarch64)
        UNAME_M="aarch64"
        # -Os like Linux ARM64.
        RT_FLAGS="-std=c11 -Os -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
        RT_PROBE_FLAGS="-fno-jump-tables -falign-functions=1 -fno-addrsig"
        STRIP_MODE="none"
        ;;
      x86_64)
        # llvm-strip (llvm-mingw hosts) --strip-unneeded drops the CStat symbols
        # that carry a COFF .bss member's size, so it materializes the zero-filled
        # .bss into the object as raw data: the member grows several-fold without
        # one linked byte changing. Keep the unstripped object there, like ARM64
        # above; GNU strip (MSYS2 UCRT64) keeps the coff mode.
        if command -v strip >/dev/null 2>&1 && strip --version 2>/dev/null | head -n 1 | grep -qi llvm; then
          STRIP_MODE="none"
        fi
        ;;
    esac
    # llvm-ar writes COFF members into a COFF-format archive with a second
    # (MSVC) linker index; MinGW's native GNU format holds one.
    AR_FORMAT="gnu"
    ;;
  *)
    CC="${CC:-cc}"
    RT_FLAGS="-std=c11 -O2 -fPIC -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-ident"
    RT_PROBE_FLAGS=""
    STRIP_MODE="elf"
    ;;
esac

# ELF and COFF: one section per function (ELF: and per datum), so
# `--gc-sections` (`/OPT:REF` on COFF) keeps only what a program reaches. The
# archive grows by the section headers and relocations; no program links them.
# COFF has no -fdata-sections: a section per literal and static there costs a
# header and a long section name each (MinGW: archive 91 KB -> 357 KB) to take
# ~0.6 KB off hello.
case "$UNAME_S" in
  Darwin) ;;
  MINGW*|MSYS*|CYGWIN*|*_NT-*) RT_FLAGS="$RT_FLAGS -ffunction-sections" ;;
  *) RT_FLAGS="$RT_FLAGS -ffunction-sections -fdata-sections" ;;
esac

# Disable implicit C floating-point contraction (FMA) unconditionally across
# all targets so runtime math matches x86_64 / ARM64 / Wasm32 bit-for-bit.
# Pass -g0 so drivers such as `zig cc` do not emit DWARF DW_AT_comp_dir into
# runtime objects across working directories.
RT_FLAGS="$RT_FLAGS -ffp-contract=off -g0"

# Optional concurrency cap (positive integer). When unset, keep unbounded
# parallel compiles (default behavior for standalone and Linux builds).
BR_JOBS=0
case "${PION_RT_JOBS:-}" in
  ""|*[!0-9]*) ;;
  *)
    _br_j="$PION_RT_JOBS"
    while [ "${_br_j#0}" != "$_br_j" ]; do _br_j="${_br_j#0}"; done
    if [ -n "$_br_j" ] && [ "${#_br_j}" -le 6 ]; then
      BR_JOBS="$_br_j"
    fi
    ;;
esac

_probe_map_flag=-ffile-prefix-map
if [ -n "$RT_PROBE_FLAGS" ] || [ "${PRINT_FLAGS:-0}" -eq 0 ]; then
  _probe_dir="$(mktemp -d)"
  _probe_pids=""
  _probe_idx=0
  for _rt_flag in $RT_PROBE_FLAGS; do
    _probe_idx=$((_probe_idx + 1))
    if [ "$BR_JOBS" -eq 1 ]; then
      if printf 'int x;\n' | "$CC" -Werror "$_rt_flag" -x c -c - -o /dev/null 2>/dev/null; then
        : > "$_probe_dir/f.$_probe_idx"
      fi
    else
      (
        if printf 'int x;\n' | "$CC" -Werror "$_rt_flag" -x c -c - -o /dev/null 2>/dev/null; then
          : > "$_probe_dir/f.$_probe_idx"
        fi
      ) &
      _probe_pids="$_probe_pids $!"
    fi
  done
  if [ "$PRINT_FLAGS" -eq 0 ]; then
    if [ "$BR_JOBS" -eq 1 ]; then
      if "$CC" -Werror "$_probe_map_flag=$ROOT_DIR=." -x c -c - -o "$_probe_dir/map.o" </dev/null 2>/dev/null; then
        : > "$_probe_dir/map_ok"
      fi
    else
      (
        if "$CC" -Werror "$_probe_map_flag=$ROOT_DIR=." -x c -c - -o "$_probe_dir/map.o" </dev/null 2>/dev/null; then
          : > "$_probe_dir/map_ok"
        fi
      ) &
      _probe_pids="$_probe_pids $!"
    fi
  fi
  for _probe_pid in $_probe_pids; do
    wait "$_probe_pid" || true
  done
  _probe_idx=0
  for _rt_flag in $RT_PROBE_FLAGS; do
    _probe_idx=$((_probe_idx + 1))
    if [ -f "$_probe_dir/f.$_probe_idx" ]; then
      RT_FLAGS="$RT_FLAGS $_rt_flag"
    fi
  done
  if [ "$PRINT_FLAGS" -eq 0 ] && [ ! -f "$_probe_dir/map_ok" ]; then
    _probe_map_flag=-fdebug-prefix-map
  fi
  rm -rf "$_probe_dir"
  _probe_dir=""
fi

PION_RT_EXTRA_CFLAGS="${PION_RT_EXTRA_CFLAGS:-}"
if [ "$PRINT_FLAGS" -eq 1 ]; then
  if [ -n "$PION_RT_EXTRA_CFLAGS" ]; then
    printf '%s %s\n' "$RT_FLAGS" "$PION_RT_EXTRA_CFLAGS"
  else
    printf '%s\n' "$RT_FLAGS"
  fi
  DONE=1
  exit 0
fi

case " $RT_FLAGS " in
  *" -march=x86-64 "*)
    _bad_isa_macros=$("$CC" -march=x86-64 -dM -E -x c /dev/null 2>/dev/null | grep -E '^#define (__AVX__|__AVX2__|__BMI__|__SSE3__)\b' || true)
    if [ -n "$_bad_isa_macros" ]; then
      echo "FAIL: build-runtime.sh: $CC -march=x86-64 enabled non-baseline ISA macro(s):" >&2
      printf '%s\n' "$_bad_isa_macros" >&2
      exit 1
    fi
    ;;
esac

STEP="preparing the output paths"
PUBLISH_OBJ_DIR=""
if [ "$HAS_OUT_DIR" -eq 1 ]; then
  if [ -e "$OUT_DIR" ] && [ ! -d "$OUT_DIR" ]; then
    echo "error: --out-dir exists and is not a directory: $OUT_DIR" >&2
    exit 2
  fi
  PUBLISH_OBJ_DIR="$OUT_DIR"
  [ "$HAS_RT_LIB" -eq 1 ] || RT_LIB="$OUT_DIR/libpionrt.a"
  [ "$HAS_CLI_LIB" -eq 1 ] || CLI_LIB="$OUT_DIR/libpionrt_cli.a"
  [ "$HAS_SIMD_LIB" -eq 1 ] || SIMD_LIB="$OUT_DIR/libpionrt_simd.a"
  if [ "$BUILD_SIMD" -eq 0 ] && [ -f "$RT_DIR/pion_simd.c" ]; then
    BUILD_SIMD=1
  fi
elif [ "$HAS_RT_LIB" -eq 1 ] || [ "$HAS_CLI_LIB" -eq 1 ] || [ "$HAS_SIMD_LIB" -eq 1 ]; then
  # Custom archive path without --out-dir: keep the Pion source tree untouched.
  if [ "$HAS_RT_LIB" -eq 0 ]; then
    if [ "$HAS_CLI_LIB" -eq 1 ]; then
      RT_LIB="$(dirname -- "$CLI_LIB")/libpionrt.a"
    else
      RT_LIB="$(dirname -- "$SIMD_LIB")/libpionrt.a"
    fi
  fi
  if [ "$HAS_CLI_LIB" -eq 0 ]; then
    CLI_LIB="$(dirname -- "$RT_LIB")/libpionrt_cli.a"
  fi
  if [ "$HAS_SIMD_LIB" -eq 0 ]; then
    SIMD_LIB="$(dirname -- "$RT_LIB")/libpionrt_simd.a"
  fi
else
  OUT_DIR="$ROOT_DIR/out"
  PUBLISH_OBJ_DIR="$OUT_DIR"
  RT_LIB="$OUT_DIR/libpionrt.a"
  CLI_LIB="$OUT_DIR/libpionrt_cli.a"
  SIMD_LIB="$OUT_DIR/libpionrt_simd.a"
  if [ "$BUILD_SIMD" -eq 0 ] && [ -f "$RT_DIR/pion_simd.c" ]; then
    BUILD_SIMD=1
  fi
fi

validate_output_file_arg "--rt-lib" "$RT_LIB"
if [ "$BUILD_CLI" -eq 1 ]; then
  validate_output_file_arg "--cli-lib" "$CLI_LIB"
fi
if [ "$BUILD_SIMD" -eq 1 ]; then
  validate_output_file_arg "--simd-lib" "$SIMD_LIB"
fi

RT_OBJ_OUT=""
IO_OBJ_OUT=""
CLI_OBJ_OUT=""
SIMD_OBJ_OUT=""
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  RT_OBJ_OUT="$PUBLISH_OBJ_DIR/pion_rt.o"
  IO_OBJ_OUT="$PUBLISH_OBJ_DIR/pion_io.o"
  validate_output_file_arg "pion_rt.o" "$RT_OBJ_OUT"
  validate_output_file_arg "pion_io.o" "$IO_OBJ_OUT"
  if [ "$BUILD_CLI" -eq 1 ]; then
    CLI_OBJ_OUT="$PUBLISH_OBJ_DIR/pion_cli.o"
    validate_output_file_arg "pion_cli.o" "$CLI_OBJ_OUT"
  fi
  if [ "$BUILD_SIMD" -eq 1 ]; then
    SIMD_OBJ_OUT="$PUBLISH_OBJ_DIR/pion_simd.o"
    validate_output_file_arg "pion_simd.o" "$SIMD_OBJ_OUT"
  fi
fi

# Create parent directories and re-validate every final output target so
# parent/child overlaps (e.g. --rt-lib sub --cli-lib sub/b.a) fail before compiling.
mkdir -p "$(dirname -- "$RT_LIB")"
if [ "$BUILD_CLI" -eq 1 ]; then
  mkdir -p "$(dirname -- "$CLI_LIB")"
fi
if [ "$BUILD_SIMD" -eq 1 ]; then
  mkdir -p "$(dirname -- "$SIMD_LIB")"
fi
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  mkdir -p "$PUBLISH_OBJ_DIR"
fi

validate_output_file_arg "--rt-lib" "$RT_LIB"
if [ "$BUILD_CLI" -eq 1 ]; then
  validate_output_file_arg "--cli-lib" "$CLI_LIB"
fi
if [ "$BUILD_SIMD" -eq 1 ]; then
  validate_output_file_arg "--simd-lib" "$SIMD_LIB"
fi
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  validate_output_file_arg "pion_rt.o" "$RT_OBJ_OUT"
  validate_output_file_arg "pion_io.o" "$IO_OBJ_OUT"
  if [ "$BUILD_CLI" -eq 1 ]; then
    validate_output_file_arg "pion_cli.o" "$CLI_OBJ_OUT"
  fi
  if [ "$BUILD_SIMD" -eq 1 ]; then
    validate_output_file_arg "pion_simd.o" "$SIMD_OBJ_OUT"
  fi
fi

# Always compile and archive inside a private per-invocation temp directory so
# concurrent builds sharing --out-dir never clobber each other's .o inputs, and
# no destination file is modified until every compile and the size gate pass.
WORK_DIR="$(mktemp -d)"

# Let the target filesystem decide whether any two final output paths collide
# (covers symlinks, parent/basename case-insensitivity, Unicode NFC/NFD, etc.)
# by exclusively claiming a unique sibling marker directory per output, plus
# `-ef` for already-existing hardlinks/symlinks.
CLAIM_SUFFIX=".pion-rt-claim.$$"
claim_target() {
  _var="$1"
  _label="$2"
  _path="$3"
  _c="${_path}${CLAIM_SUFFIX}"
  if ! mkdir "$_c" 2>/dev/null; then
    echo "error: output path collides with another output destination ($_label): $_path" >&2
    exit 2
  fi
  eval "$_var=\"\$_c\""
}

check_not_same_existing() {
  _n1="$1"
  _p1="$2"
  _n2="$3"
  _p2="$4"
  if [ -e "$_p1" ] && [ -e "$_p2" ] && [ "$_p1" -ef "$_p2" ]; then
    echo "error: $_n1 and $_n2 resolve to the same existing file: $_p1 / $_p2" >&2
    exit 2
  fi
}

claim_target CLAIM_RT "--rt-lib" "$RT_LIB"
if [ "$BUILD_CLI" -eq 1 ]; then
  claim_target CLAIM_CLI "--cli-lib" "$CLI_LIB"
  check_not_same_existing "--rt-lib" "$RT_LIB" "--cli-lib" "$CLI_LIB"
fi
if [ "$BUILD_SIMD" -eq 1 ]; then
  claim_target CLAIM_SIMD "--simd-lib" "$SIMD_LIB"
  check_not_same_existing "--rt-lib" "$RT_LIB" "--simd-lib" "$SIMD_LIB"
  if [ "$BUILD_CLI" -eq 1 ]; then
    check_not_same_existing "--cli-lib" "$CLI_LIB" "--simd-lib" "$SIMD_LIB"
  fi
fi
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  claim_target CLAIM_RTO "pion_rt.o" "$RT_OBJ_OUT"
  claim_target CLAIM_IOO "pion_io.o" "$IO_OBJ_OUT"
  check_not_same_existing "--rt-lib" "$RT_LIB" "pion_rt.o" "$RT_OBJ_OUT"
  check_not_same_existing "--rt-lib" "$RT_LIB" "pion_io.o" "$IO_OBJ_OUT"
  check_not_same_existing "pion_rt.o" "$RT_OBJ_OUT" "pion_io.o" "$IO_OBJ_OUT"
  if [ "$BUILD_CLI" -eq 1 ]; then
    claim_target CLAIM_CLIO "pion_cli.o" "$CLI_OBJ_OUT"
    check_not_same_existing "--cli-lib" "$CLI_LIB" "pion_rt.o" "$RT_OBJ_OUT"
    check_not_same_existing "--cli-lib" "$CLI_LIB" "pion_io.o" "$IO_OBJ_OUT"
    check_not_same_existing "--rt-lib" "$RT_LIB" "pion_cli.o" "$CLI_OBJ_OUT"
    check_not_same_existing "--cli-lib" "$CLI_LIB" "pion_cli.o" "$CLI_OBJ_OUT"
    check_not_same_existing "pion_io.o" "$IO_OBJ_OUT" "pion_cli.o" "$CLI_OBJ_OUT"
  fi
  if [ "$BUILD_SIMD" -eq 1 ]; then
    claim_target CLAIM_SIMDO "pion_simd.o" "$SIMD_OBJ_OUT"
    check_not_same_existing "--simd-lib" "$SIMD_LIB" "pion_simd.o" "$SIMD_OBJ_OUT"
    check_not_same_existing "--rt-lib" "$RT_LIB" "pion_simd.o" "$SIMD_OBJ_OUT"
    check_not_same_existing "pion_io.o" "$IO_OBJ_OUT" "pion_simd.o" "$SIMD_OBJ_OUT"
  fi
fi
rmdir "$CLAIM_RT" && CLAIM_RT=""
[ -z "$CLAIM_CLI" ] || { rmdir "$CLAIM_CLI" && CLAIM_CLI=""; }
[ -z "$CLAIM_SIMD" ] || { rmdir "$CLAIM_SIMD" && CLAIM_SIMD=""; }
[ -z "$CLAIM_RTO" ] || { rmdir "$CLAIM_RTO" && CLAIM_RTO=""; }
[ -z "$CLAIM_IOO" ] || { rmdir "$CLAIM_IOO" && CLAIM_IOO=""; }
[ -z "$CLAIM_CLIO" ] || { rmdir "$CLAIM_CLIO" && CLAIM_CLIO=""; }
[ -z "$CLAIM_SIMDO" ] || { rmdir "$CLAIM_SIMDO" && CLAIM_SIMDO=""; }

STEP="identifying the archiver and the sources"
# MSYS2 CLANGARM64 ships llvm-ar, not binutils' ar.
PION_AR="ar"
if ! command -v ar >/dev/null 2>&1 && command -v llvm-ar >/dev/null 2>&1; then
  PION_AR="llvm-ar"
fi
if [ -n "$AR_FORMAT" ] && "$PION_AR" --version 2>/dev/null | grep -q LLVM; then
  PION_AR_FLAGS="--format=$AR_FORMAT"
else
  PION_AR_FLAGS=""
fi
pion_ar() {
  if [ "$UNAME_S" = "Darwin" ]; then
    ZERO_AR_DATE=1 "$PION_AR" rcs "$@"
  else
    # shellcheck disable=SC2086
    "$PION_AR" $PION_AR_FLAGS rcsD "$@"
  fi
}

RT_OBJ="$WORK_DIR/pion_rt.o"
# Optional host I/O compiled from runtime/pion_rt.c as its own member so
# minimal programs do not pull its Win32 import table or poll table.
IO_OBJ="$WORK_DIR/pion_io.o"
# The `pion_math_*` libm wrappers are their own member, linked only by programs
# that call one: on ELF, the rest get no `DT_NEEDED libm.so.6` (pionc links
# `-lm` as needed). Same flags as pion_rt.o.
MATH_OBJ="$WORK_DIR/pion_math.o"
# Cold stub for `pion_rt_budget_counters`, linked only by programs that call it
# (`+0 B` in `hello` and all other callers). `libpionrt_prof.a` replaces it via `pion_prof.c`.
BUDGET_OBJ="$WORK_DIR/pion_budget_stub.o"
# Runtime-dispatched AVX2/ERMS memcpy/memmove/memset for static x86_64-linux-musl
# only (+0 B on glibc Linux, macOS, Linux ARM64, and Windows).
BUILD_MUSL_X64_MEM=0
MUSL_MEM_OBJ=""
if [ "$UNAME_S" = "Linux" ] && { [ "$UNAME_M" = "x86_64" ] || [ "$UNAME_M" = "amd64" ]; } && [ -f "$RT_DIR/pion_musl_x64_mem.c" ]; then
  if printf '#include <limits.h>\n#if defined(__x86_64__) && defined(__linux__) && !defined(__GLIBC__) && !defined(__ANDROID__) && !defined(__OHOS__)\nint ok;\n#else\n#error not musl x64\n#endif\n' | "$CC" -E -x c - >/dev/null 2>&1; then
    BUILD_MUSL_X64_MEM=1
    MUSL_MEM_OBJ="$WORK_DIR/pion_musl_x64_mem.o"
  fi
fi
# SHA-256 of stdin as 64 lowercase hex ("" without a hashing tool).
pion_sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -c1-64
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | cut -c1-64
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 -r | cut -c1-64
  else
    cat >/dev/null
  fi
}

# libpionrt_cli.a also carries the SIMD members: `pionc` calls them itself
# (`pion_simd_find_str` in ssa_dedup), so a hand-written Stage 0 link
# `cc seed.o libpionrt_cli.a -lm -lpthread` must resolve without
# libpionrt_simd.a. Archive members link lazily, so a link that passes
# libpionrt_simd.a ahead of it too still takes each member once. Compiling
# them for --cli alone never writes a libpionrt_simd.a nobody asked for.
NEED_SIMD_OBJS=$BUILD_SIMD
if [ "$BUILD_CLI" -eq 1 ] && [ -f "$RT_DIR/pion_simd.c" ]; then
  NEED_SIMD_OBJS=1
fi
SIMD_MEMBERS=""
if [ "$NEED_SIMD_OBJS" -eq 1 ]; then
  # Separate archive members (one per optional kernel family) so a binary
  # links only the members whose symbols it references (+0 B otherwise).
  for _simd_member in pion_simd_strip pion_simd_f32 pion_simd_bytes pion_simd_crc32 pion_simd_crc32c pion_simd_blake3 pion_simd_teddy pion_simd_csv; do
    [ -f "$RT_DIR/$_simd_member.c" ] || continue
    SIMD_MEMBERS="$SIMD_MEMBERS $_simd_member"
  done
fi

CLI_OBJ=""
if [ "$BUILD_CLI" -eq 1 ]; then
  CLI_OBJ="$WORK_DIR/pion_cli.o"
  # The runtime's source identity, half of `pionc`'s semantic compiler id
  # (runtime/pion_cli.c `pion_cli_compiler_id`, SPEC.md "Compiler Fingerprint"):
  # the sources compiled into libpionrt_cli.a (the SIMD members included),
  # never the host compiler or its
  # flags (this script passes no macro that changes what they do). Custom
  # PION_RT_EXTRA_CFLAGS can pull in inputs this hash does not see (`-include`,
  # `-D...`, `-I...`), and without a hashing tool there is nothing to compile
  # in: then no id, and `pionc` keys its cache on its own image, as before.
  CLI_SRC_ID=""
  if [ -z "$PION_RT_EXTRA_CFLAGS" ]; then
    _cli_srcs="pion_rt.h pion_prof.h pion_rt.c pion_math.c pion_budget_stub.c pion_cli.c"
    if [ "$BUILD_MUSL_X64_MEM" -eq 1 ]; then
      _cli_srcs="$_cli_srcs pion_musl_x64_mem.c"
    fi
    if [ "$NEED_SIMD_OBJS" -eq 1 ]; then
      _cli_srcs="$_cli_srcs pion_simd.c"
      for _simd_member in $SIMD_MEMBERS; do
        _cli_srcs="$_cli_srcs $_simd_member.c"
      done
    fi
    if command -v python3 >/dev/null 2>&1 && [ "${MSYS_NO_PATHCONV:-}" != 1 ] && [ "${MSYS2_ARG_CONV_EXCL:-}" != '*' ]; then
      # shellcheck disable=SC2086
      CLI_SRC_ID="$(python3 -S -c '
import hashlib, os, sys
rt = sys.argv[1]
h = hashlib.sha256()
for name in sys.argv[2:]:
    with open(os.path.join(rt, name), "rb") as f:
        data = f.read()
    h.update(f"{name} {len(data)}\n".encode("utf-8"))
    h.update(data)
print(h.hexdigest())
' "$RT_DIR" $_cli_srcs)"
    else
      CLI_SRC_ID="$(
        for _f in $_cli_srcs; do
          printf '%s %s\n' "$_f" "$(wc -c < "$RT_DIR/$_f" | tr -d ' ')"
          cat "$RT_DIR/$_f"
        done | pion_sha256_stdin
      )"
    fi
  fi
  # This identifies the checkout for --version only. Never fold it into
  # CLI_SRC_ID, which tracks the runtime sources across unrelated commits.
  git_rev=""
  if [ "${PION_EMBED_GIT_REV:-}" = 1 ] && [ -e "$ROOT_DIR/.git" ] &&
     dirty=$(git -C "$ROOT_DIR" status --porcelain 2>/dev/null) &&
     [ -z "$dirty" ] &&
     rev=$(git -C "$ROOT_DIR" rev-parse --verify HEAD 2>/dev/null); then
    case "$rev" in
      *[!0123456789abcdef]*) ;;
      *) case ${#rev} in 40|64) git_rev=$rev ;; esac ;;
    esac
  fi
  CLI_ID_DEF=""
  case "$CLI_SRC_ID" in
    *[!0-9a-f]*|"") ;;
    *) [ "${#CLI_SRC_ID}" -eq 64 ] && CLI_ID_DEF="-DPION_CLI_SRC_ID=\"$CLI_SRC_ID\"" ;;
  esac
fi

SIMD_OBJ=""
if [ "$NEED_SIMD_OBJS" -eq 1 ]; then
  SIMD_OBJ="$WORK_DIR/pion_simd.o"
  # Keep -O2 (never -Os) for SIMD kernels, and preserve Windows SEH unwind
  # tables (.pdata/.xdata) so RtlUnwindEx / longjmp / C++ unwind can walk
  # through pion_simd_* frames cleanly.
  _simd_is_win=0
  case "$UNAME_S" in
    MINGW*|MSYS*|CYGWIN*|*_NT-*) _simd_is_win=1 ;;
  esac
  SIMD_FLAGS=""
  for _f in $RT_FLAGS; do
    # Each SIMD kernel family is its own archive member, linked only when a
    # program calls it; per-function sections would add nothing but headers
    # (and, on Windows, a .pdata/.xdata pair per function that MinGW ld keeps).
    if [ "$_f" = "-ffunction-sections" ] || [ "$_f" = "-fdata-sections" ]; then
      continue
    fi
    if [ "$_f" = "-Os" ]; then
      _f="-O2"
    elif [ "$_simd_is_win" -eq 1 ] && { [ "$_f" = "-fno-unwind-tables" ] || [ "$_f" = "-fno-asynchronous-unwind-tables" ]; }; then
      continue
    fi
    SIMD_FLAGS="${SIMD_FLAGS:+$SIMD_FLAGS }$_f"
  done
fi

# Only compilation overlaps. Keep flags, diagnostics and archive order
# deterministic regardless of which translation unit finishes first.
STEP="starting the compilers"
compile_pids=""
compile_active=0
compile_units=""
compile_failed=0
map_flag="$_probe_map_flag"
compile_unit_src() {
  _obj=$1
  _src=$2
  shift 2
  compile_units="$compile_units $_obj"
  if [ "$BR_JOBS" -eq 1 ]; then
    if ! "$CC" "$@" -fno-ident "$map_flag=$ROOT_DIR=." -Wall -Wextra -Werror -c "$RT_DIR/$_src.c" -o "$WORK_DIR/$_obj.o" > "$WORK_DIR/$_obj.log" 2>&1; then
      echo "FAIL: compiling $_obj.c" >&2
      compile_failed=1
    fi
    return 0
  fi
  if [ "$BR_JOBS" -gt 1 ] && [ "$compile_active" -ge "$BR_JOBS" ]; then
    _head="${compile_pids%% *}"
    case "$compile_pids" in
      *" "*) compile_pids="${compile_pids#* }" ;;
      *) compile_pids="" ;;
    esac
    compile_active=$((compile_active - 1))
    if ! wait "${_head%%:*}"; then
      echo "FAIL: compiling ${_head#*:}.c" >&2
      compile_failed=1
    fi
  fi
  "$CC" "$@" -fno-ident "$map_flag=$ROOT_DIR=." -Wall -Wextra -Werror -c "$RT_DIR/$_src.c" -o "$WORK_DIR/$_obj.o" > "$WORK_DIR/$_obj.log" 2>&1 &
  compile_pids="${compile_pids:+$compile_pids }$!:$_obj"
  compile_active=$((compile_active + 1))
}
compile_unit() {
  _unit=$1
  shift
  compile_unit_src "$_unit" "$_unit" "$@"
}

set -f
# shellcheck disable=SC2086
compile_unit_src pion_rt pion_rt $RT_FLAGS -DPION_RT_CORE_ONLY $PION_RT_EXTRA_CFLAGS
# shellcheck disable=SC2086
compile_unit_src pion_io pion_rt $RT_FLAGS -DPION_RT_IO_ONLY $PION_RT_EXTRA_CFLAGS
# shellcheck disable=SC2086
compile_unit pion_math $RT_FLAGS $PION_RT_EXTRA_CFLAGS
# shellcheck disable=SC2086
compile_unit pion_budget_stub $RT_FLAGS $PION_RT_EXTRA_CFLAGS
if [ "$BUILD_MUSL_X64_MEM" -eq 1 ]; then
  # shellcheck disable=SC2086
  compile_unit pion_musl_x64_mem $RT_FLAGS -O2 -fno-builtin $PION_RT_EXTRA_CFLAGS
fi
if [ "$BUILD_CLI" -eq 1 ]; then
  # shellcheck disable=SC2086
  case "$UNAME_S" in
    MINGW*|MSYS*|CYGWIN*|*_NT-*) compile_unit pion_cli_link_id $RT_FLAGS ;;
  esac
  compile_unit pion_cli $RT_FLAGS $PION_RT_EXTRA_CFLAGS $CLI_ID_DEF "-DPION_GIT_REV=\"$git_rev\""
fi
if [ "$NEED_SIMD_OBJS" -eq 1 ]; then
  # shellcheck disable=SC2086
  compile_unit pion_simd $SIMD_FLAGS $PION_RT_EXTRA_CFLAGS
  for _simd_member in $SIMD_MEMBERS; do
    # pion_simd_bytes holds six entry points that callers use one or two at a
    # time (std/regex: the two substring searches): per-function sections let
    # an ELF link drop the rest (Mach-O dead-strips per symbol already; COFF
    # keeps one unit, see above).
    _simd_member_flags=""
    if { [ "$_simd_member" = "pion_simd_bytes" ] || [ "$_simd_member" = "pion_simd_teddy" ]; } && [ "$STRIP_MODE" = "elf" ] && [ "$_simd_is_win" -eq 0 ]; then
      _simd_member_flags="-ffunction-sections -fdata-sections"
    fi
    # shellcheck disable=SC2086
    compile_unit "$_simd_member" $SIMD_FLAGS $_simd_member_flags $PION_RT_EXTRA_CFLAGS
  done
fi
set +f

STEP="waiting for the compilers"
for _job in $compile_pids; do
  _unit=${_job#*:}
  if ! wait "${_job%%:*}"; then
    echo "FAIL: compiling $_unit.c" >&2
    compile_failed=1
  fi
done
for _unit in $compile_units; do
  cat "$WORK_DIR/$_unit.log" >&2
done
[ "$compile_failed" -eq 0 ] || exit 1

STEP="archiving libpionrt.a"
set -- "$RT_OBJ" "$IO_OBJ" "$MATH_OBJ" "$BUDGET_OBJ"
if [ "$BUILD_MUSL_X64_MEM" -eq 1 ]; then
  set -- "$@" "$MUSL_MEM_OBJ"
fi
for _rt_member in "$@"; do
  if [ "$STRIP_MODE" = "darwin" ] && command -v strip >/dev/null 2>&1; then
    strip -x "$_rt_member"
  elif { [ "$STRIP_MODE" = "elf" ] || [ "$STRIP_MODE" = "coff" ]; } && command -v strip >/dev/null 2>&1; then
    if [ "$_rt_member" = "$MUSL_MEM_OBJ" ]; then
      strip --strip-unneeded \
        -K pion_musl_memset_avx2 -K pion_musl_copy_fwd_avx2 \
        -K pion_musl_memmove_bwd_avx2 \
        "$_rt_member"
    else
      strip --strip-unneeded "$_rt_member"
    fi
  fi
done
# Normalize archive member permissions inside private 0700 WORK_DIR so Darwin `ar`
# headers are deterministic regardless of the caller's umask, while output files
# still respect the caller's umask.
chmod 0644 "$@"

RT_LIB_TMP="${RT_LIB}.rt.tmp.$$"
rm -f "$RT_LIB_TMP"
pion_ar "$RT_LIB_TMP" "$@"

LIB_SIZE="$(wc -c < "$RT_LIB_TMP" | tr -d ' ')"
# The archive size is printed, not gated: its section headers, symbol table and
# relocations are never linked into a program. What a program pays for is gated
# below (the runtime's code + read-only data: all three members) and by the `hello` row.
echo "libpionrt.a (${UNAME_S}/${UNAME_M}): ${LIB_SIZE} bytes"
if [ "$SIZE_GATE" -eq 1 ]; then
  if [ "$BUILD_MUSL_X64_MEM" -eq 1 ]; then
    CC="$CC" sh "$ROOT_DIR/scripts/check-example-size.sh" libpionrt "$RT_OBJ" "$IO_OBJ" "$MATH_OBJ" "$MUSL_MEM_OBJ" || {
      rm -f "$RT_LIB_TMP"
      exit 1
    }
  else
    CC="$CC" sh "$ROOT_DIR/scripts/check-example-size.sh" libpionrt "$RT_OBJ" "$IO_OBJ" "$MATH_OBJ" || {
      rm -f "$RT_LIB_TMP"
      exit 1
    }
  fi
fi

STEP="archiving the CLI and SIMD libraries"
# Strip every SIMD object once: libpionrt_cli.a and libpionrt_simd.a archive
# the same bytes.
if [ "$NEED_SIMD_OBJS" -eq 1 ]; then
  _strip_keep_syms=""
  if [ "$STRIP_MODE" = "elf" ] && { [ "$UNAME_M" = "x86_64" ] || [ "$UNAME_M" = "amd64" ]; }; then
    # Preserve CPUID/XGETBV-gated static kernel symbol names so objdump-based
    # baseline ISA verification (scripts/check-x86-64-baseline.py) can attribute
    # them accurately in archives and linked binaries (+0 B text+rodata).
    for _ksym in \
      pion_fill_rgba8_avx2 pion_over_solid_rgba8_avx2 pion_over_rgba8_avx2 \
      pion_over_solid_mask_rgba8_avx2 pion_over_mask_rgba8_avx2 \
      pion_dot_i8_avx2 pion_matvec_i8_avx2 pion_simd_f32_avx2 \
      pion_sb_find1_avx2 pion_sb_find2_avx2 pion_sb_find3_avx2 pion_sb_find4_avx2 \
      pion_sb_find_as2_avx2 pion_sb_find_co2_avx2 pion_sb_sub_avx2 \
      pion_sb_mismatch_avx2 pion_sb_chars_avx2 pion_sb_ones_popcnt \
      pion_f32v_lerp_avx2 pion_f32v_scaled_avx2 pion_f32v_floor_avx2 \
      crc_blocks crc32c_hw \
      pion_b3_hash4_ssse3 pion_b3_hash4_avx2 \
      pion_teddy_find1_ssse3 pion_teddy_find1_avx2 \
      pion_teddy_find2_ssse3 pion_teddy_find2_avx2 \
      pion_csv_masks_avx2; do
      _strip_keep_syms="$_strip_keep_syms -K $_ksym"
    done
  fi
  set --
  for _simd_unit in pion_simd $SIMD_MEMBERS; do
    _simd_obj="$WORK_DIR/$_simd_unit.o"
    if [ "$STRIP_MODE" = "darwin" ] && command -v strip >/dev/null 2>&1; then
      strip -x "$_simd_obj"
    elif [ "$STRIP_MODE" = "elf" ] && command -v strip >/dev/null 2>&1; then
      # Never run GNU strip --strip-unneeded on COFF SIMD objects: it preserves
      # Windows SEH .pdata/.xdata unwind tables whose local symbol references
      # binutils strip corrupts (causing UCRT RtlUnwindEx/longjmp SIGSEGV).
      # shellcheck disable=SC2086 # Split fixed -K <sym> flags.
      strip --strip-unneeded $_strip_keep_syms "$_simd_obj"
    fi
    set -- "$@" "$_simd_obj"
  done
  chmod 0644 "$@"
fi

if [ "$BUILD_CLI" -eq 1 ]; then
  chmod 0644 "$CLI_OBJ"
  CLI_LIB_TMP="${CLI_LIB}.cli.tmp.$$"
  rm -f "$CLI_LIB_TMP"
  set -- "$RT_OBJ" "$IO_OBJ" "$MATH_OBJ" "$BUDGET_OBJ" "$CLI_OBJ"
  if [ "$BUILD_MUSL_X64_MEM" -eq 1 ]; then
    set -- "$@" "$MUSL_MEM_OBJ"
  fi
  if [ -f "$WORK_DIR/pion_cli_link_id.o" ]; then
    set -- "$@" "$WORK_DIR/pion_cli_link_id.o"
  fi
  if [ "$NEED_SIMD_OBJS" -eq 1 ]; then
    for _simd_unit in pion_simd $SIMD_MEMBERS; do
      set -- "$@" "$WORK_DIR/$_simd_unit.o"
    done
  fi
  pion_ar "$CLI_LIB_TMP" "$@"
fi

if [ "$BUILD_SIMD" -eq 1 ]; then
  SIMD_LIB_TMP="${SIMD_LIB}.simd.tmp.$$"
  rm -f "$SIMD_LIB_TMP"
  set --
  for _simd_unit in pion_simd $SIMD_MEMBERS; do
    set -- "$@" "$WORK_DIR/$_simd_unit.o"
  done
  pion_ar "$SIMD_LIB_TMP" "$@"
fi

if [ "$UNAME_S" = Darwin ]; then
  zero_symdef_padding "$RT_LIB_TMP" "$CLI_LIB_TMP" "$SIMD_LIB_TMP"
fi

STEP="publishing the outputs"
# Stage loose .o files for --out-dir callers before atomic publication.
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  RT_OBJ_TMP="$PUBLISH_OBJ_DIR/pion_rt.o.rto.tmp.$$"
  cat "$RT_OBJ" > "$RT_OBJ_TMP"
  IO_OBJ_TMP="$PUBLISH_OBJ_DIR/pion_io.o.ioo.tmp.$$"
  cat "$IO_OBJ" > "$IO_OBJ_TMP"
  if [ "$BUILD_CLI" -eq 1 ]; then
    CLI_OBJ_TMP="$PUBLISH_OBJ_DIR/pion_cli.o.clio.tmp.$$"
    cat "$CLI_OBJ" > "$CLI_OBJ_TMP"
  fi
  if [ "$BUILD_SIMD" -eq 1 ]; then
    SIMD_OBJ_TMP="$PUBLISH_OBJ_DIR/pion_simd.o.simdo.tmp.$$"
    cat "$SIMD_OBJ" > "$SIMD_OBJ_TMP"
  fi
fi

# All compiles and gates passed: atomically publish outputs.
mv -f "$RT_LIB_TMP" "$RT_LIB"
RT_LIB_TMP=""
if [ "$BUILD_CLI" -eq 1 ]; then
  mv -f "$CLI_LIB_TMP" "$CLI_LIB"
  CLI_LIB_TMP=""
fi
if [ "$BUILD_SIMD" -eq 1 ]; then
  mv -f "$SIMD_LIB_TMP" "$SIMD_LIB"
  SIMD_LIB_TMP=""
fi
if [ -n "$PUBLISH_OBJ_DIR" ]; then
  mv -f "$RT_OBJ_TMP" "$RT_OBJ_OUT"
  RT_OBJ_TMP=""
  mv -f "$IO_OBJ_TMP" "$IO_OBJ_OUT"
  IO_OBJ_TMP=""
  if [ "$BUILD_CLI" -eq 1 ]; then
    mv -f "$CLI_OBJ_TMP" "$CLI_OBJ_OUT"
    CLI_OBJ_TMP=""
  fi
  if [ "$BUILD_SIMD" -eq 1 ]; then
    mv -f "$SIMD_OBJ_TMP" "$SIMD_OBJ_OUT"
    SIMD_OBJ_TMP=""
  fi
fi
DONE=1
