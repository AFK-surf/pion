#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
QBE_DIR="$ROOT_DIR/vendor/qbe"
OUT_BIN="${1:-$ROOT_DIR/out/qbe}"
BUILD_DIR="$ROOT_DIR/out/qbe-build"

mkdir -p "$(dirname -- "$OUT_BIN")" "$BUILD_DIR"

# Generate config.h outside vendor/qbe so the source tree stays clean
OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS" in
    *Darwin*)
        case "$ARCH" in
            *arm64*) DEFTGT="T_arm64_apple" ;;
            *)       DEFTGT="T_amd64_apple" ;;
        esac
        ;;
    *MINGW*|*MSYS*|*CYGWIN*|*_NT-*)
        # MSYS2's own runtime is x86_64 (emulated on ARM64 hosts), so its
        # `uname -m` cannot tell: the toolchain in use decides.
        . "$ROOT_DIR/scripts/win-arch.sh"
        ARCH="$(pion_win_arch "${CC:-}")"
        case "$ARCH" in
            *aarch64*|*arm64*|*ARM64*) DEFTGT="T_arm64_win" ;;
            *)                         DEFTGT="T_amd64_win" ;;
        esac
        ;;
    *)
        case "$ARCH" in
            *aarch64*|*arm64*) DEFTGT="T_arm64" ;;
            *riscv64*)         DEFTGT="T_rv64" ;;
            *)                 DEFTGT="T_amd64_sysv" ;;
        esac
        ;;
esac
printf '#define Deftgt %s\n' "$DEFTGT" > "$BUILD_DIR/config.h"

if [ -z "${CC:-}" ]; then
    case "$OS" in
        *Darwin*) CC="clang" ;;
        *MINGW*|*MSYS*|*CYGWIN*|*_NT-*)
            if command -v gcc >/dev/null 2>&1; then CC="gcc"; else CC="clang"; fi ;;
        *)
            if command -v cc >/dev/null 2>&1; then
                CC="cc"
            elif command -v clang >/dev/null 2>&1; then
                CC="clang"
            else
                CC="gcc"
            fi
            ;;
    esac
fi
T0="$(python3 -c 'import time; print(int(time.time()*1000))')"

SRCS="main util parse abi cfg mem ssa alias load copy fold gvn gcm simpl ifopt live spill rega emit \
amd64/targ amd64/sysv amd64/isel amd64/emit amd64/winabi amd64/elf \
arm64/targ arm64/abi arm64/isel arm64/emit arm64/macho \
rv64/targ rv64/abi rv64/isel rv64/emit"

mkdir -p "$BUILD_DIR/amd64" "$BUILD_DIR/arm64" "$BUILD_DIR/rv64"

PIDS=""
OBJS=""
for s in $SRCS; do
    obj="$BUILD_DIR/$s.o"
    OBJS="$OBJS $obj"
    "$CC" -std=c99 -O2 -I"$BUILD_DIR" -I"$QBE_DIR" -c "$QBE_DIR/$s.c" -o "$obj" &
    PIDS="$PIDS $!"
done
for pid in $PIDS; do
    wait "$pid"
done

QBE_IS_CL=0
QBE_LINK_FLAGS=""
case "$OS" in
    *MINGW*|*MSYS*|*CYGWIN*|*_NT-*)
        # Windows defaults the main thread to a 1-2 MiB stack (Linux/macOS: 8 MiB);
        # QBE's recursive CFG/SSA/GCM passes on large functions need 16 MiB.
        case "$CC" in
            *clang-cl*|*cl.exe|*cl) QBE_IS_CL=1 ;;
            *)                      QBE_LINK_FLAGS="-Wl,--stack,16777216" ;;
        esac
        ;;
esac

if [ "$QBE_IS_CL" -eq 1 ]; then
    "$CC" -O2 $OBJS "/Fe:$OUT_BIN" /link /STACK:16777216
else
    "$CC" -O2 $OBJS $QBE_LINK_FLAGS -o "$OUT_BIN"
fi

T1="$(python3 -c 'import time; print(int(time.time()*1000))')"
SIZE="$(wc -c < "$OUT_BIN" | tr -d ' ')"
echo "Built $OUT_BIN (default target: $DEFTGT) in $((T1 - T0)) ms, size: $SIZE bytes"
