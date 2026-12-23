#!/bin/sh
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
# e2e_pair (below) points TMP_DIR at a subdirectory: its halves reset it.
P29A_TMP_DIR="$TMP_DIR"

CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
CC_BIN="${CC:-cc}"
RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
UNAME_S=$(uname -s)
UNAME_M=$(uname -m)
# Only fixed-target object checks move to Linux and the daily Mac backstop.
CHECK_OBJECTS=1
HOST_CHECKS=1
if [ "$UNAME_S" = Darwin ]; then
  if [ "${PION_OFFLOAD_ONLY:-0}" = 1 ]; then
    HOST_CHECKS=0
  elif [ "${PION_P29A_ALL:-0}" != 1 ]; then
    CHECK_OBJECTS=0
  fi
fi

# ---------------------------------------------------------------------------
# 1. All 9 POSIX / mobile targets: --emit-asm + target ISA signature check
# ---------------------------------------------------------------------------
cat > "$TMP_DIR/kernel.pion" <<'EOF'
pub extern "C" fn pion_add_mul(a : Int64, b : Int64, c : Int64) -> Int64 = "pion_add_mul" {
  a * b + c
}

pub fn main(world : World) -> Int {
  io_println(world, pion_add_mul(6L, 7L, 0L).to_string())
  0
}
EOF

if [ "$HOST_CHECKS" = 1 ]; then
check_asm_target() {
  tgt="$1"
  pat="$2"
  out_s="$TMP_DIR/kernel_${tgt}.s"
  PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --target "$tgt" --emit-asm "$out_s" "$TMP_DIR/kernel.pion"
  if [ ! -s "$out_s" ]; then
    echo "FAIL: --target $tgt --emit-asm produced empty file" >&2
    exit 1
  fi
  if ! grep -Eq "$pat" "$out_s"; then
    echo "FAIL: --target $tgt asm did not match expected pattern '$pat'" >&2
    head -n 40 "$out_s" >&2
    exit 1
  fi
  echo "  [asm OK] --target $tgt ($(wc -l < "$out_s" | tr -d ' ') lines)"
}

wait_bg_logs() {
  _w_rc=0
  _w_pids="$1"
  _w_logs="$2"
  for _w_pid in $_w_pids; do
    if ! wait "$_w_pid"; then
      _w_rc=1
    fi
  done
  for _w_log in $_w_logs; do
    cat "$_w_log"
  done
  return "$_w_rc"
}

echo "=== P29-A/B [1/4] --emit-asm across all 11 native targets ==="
ASM_PIDS=""
ASM_LOGS=""
spawn_asm_target() {
  _t="$1"
  _p="$2"
  _l="$TMP_DIR/asm_${_t}.log"
  check_asm_target "$_t" "$_p" > "$_l" 2>&1 &
  ASM_PIDS="$ASM_PIDS $!"
  ASM_LOGS="$ASM_LOGS $_l"
}
spawn_asm_target arm64_apple   '(^|[[:space:]])ret($|[[:space:]])'
spawn_asm_target amd64_apple   '(^|[[:space:]])(ret|retq)($|[[:space:]])'
spawn_asm_target amd64_sysv    '(^|[[:space:]])(ret|retq)($|[[:space:]])'
spawn_asm_target amd64_win     '(^|[[:space:]])(ret|retq)($|[[:space:]])'
spawn_asm_target arm64_win     '(^|[[:space:]])ret($|[[:space:]])'
spawn_asm_target arm64         '(^|[[:space:]])ret($|[[:space:]])'
spawn_asm_target rv64          '(^|[[:space:]])(sd|ret)($|[[:space:]])'
spawn_asm_target ios_arm64     '(^|[[:space:]])ret($|[[:space:]])'
spawn_asm_target ios_sim_arm64 '(^|[[:space:]])ret($|[[:space:]])'
spawn_asm_target android_arm64 '(^|[[:space:]])ret($|[[:space:]])'
spawn_asm_target android_x64   '(^|[[:space:]])(ret|retq)($|[[:space:]])'
wait_bg_logs "$ASM_PIDS" "$ASM_LOGS" || exit 1

# ---------------------------------------------------------------------------
# 2. --emit-staticlib (workspace package with Pion + c_sources) + C host call
# ---------------------------------------------------------------------------
echo "=== P29-A [2/4] --emit-staticlib + C host link & run ==="
PKG_DIR="$TMP_DIR/demo_lib"
mkdir -p "$PKG_DIR/src" "$PKG_DIR/csrc"

cat > "$PKG_DIR/csrc/extra.c" <<'EOF'
#include <stdint.h>
int64_t demo_c_bonus(int64_t x) { return x + 100; }
EOF

cat > "$PKG_DIR/pion.toml" <<'EOF'
[package]
name = "demo_lib"
version = "0.1.0"

[link]
c_sources = ["csrc/extra.c"]
cc_flags = ["-O2"]
EOF

cat > "$PKG_DIR/src/lib.pion" <<'EOF'
extern "C" fn demo_c_bonus(x : Int64) -> Int64 = "demo_c_bonus"

pub extern "C" fn pion_calc(a : Int64, b : Int64) -> Int64 = "pion_calc" {
  demo_c_bonus(a * b)
}
EOF

STATIC_LIB="$TMP_DIR/libdemo.a"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --emit-staticlib "$STATIC_LIB" "$PKG_DIR"
if [ ! -s "$STATIC_LIB" ]; then
  echo "FAIL: --emit-staticlib did not create $STATIC_LIB" >&2
  exit 1
fi
AR_MEMBERS=$(ar t "$STATIC_LIB" | grep -c '\.o$' || true)
echo "  libdemo.a members (.o count): $AR_MEMBERS"
if [ "$AR_MEMBERS" -lt 2 ]; then
  echo "FAIL: expected >= 2 .o members (Pion + c_sources) in libdemo.a" >&2
  ar t "$STATIC_LIB" >&2
  exit 1
fi

cat > "$TMP_DIR/host_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
extern int64_t pion_calc(int64_t a, int64_t b);
int main(void) {
    printf("static_or_dyn=%lld\n", (long long)pion_calc(6, 7));
    return 0;
}
EOF

"$CC_BIN" -O2 "$TMP_DIR/host_main.c" "$STATIC_LIB" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/host_static"
STATIC_OUT=$("$TMP_DIR/host_static")
echo "  staticlib C host -> $STATIC_OUT"
if [ "$STATIC_OUT" != "static_or_dyn=142" ]; then
  echo "FAIL: staticlib C host output mismatch: '$STATIC_OUT'" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 3. --emit-cdylib (.dylib on macOS, .so on Linux) + C host link & run
# ---------------------------------------------------------------------------
echo "=== P29-A [3/4] --emit-cdylib + C host link & run ==="
if [ "$UNAME_S" = "Darwin" ]; then
  DYLIB="$TMP_DIR/libdemo.dylib"
else
  DYLIB="$TMP_DIR/libdemo.so"
fi
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --emit-cdylib "$DYLIB" "$PKG_DIR"
if [ ! -s "$DYLIB" ]; then
  echo "FAIL: --emit-cdylib did not create $DYLIB" >&2
  exit 1
fi
echo "  cdylib file: $(file "$DYLIB")"
"$CC_BIN" -O2 "$TMP_DIR/host_main.c" "$DYLIB" -Wl,-rpath,"$TMP_DIR" -o "$TMP_DIR/host_dyn"
DYN_OUT=$("$TMP_DIR/host_dyn")
echo "  cdylib C host -> $DYN_OUT"
if [ "$DYN_OUT" != "static_or_dyn=142" ]; then
  echo "FAIL: cdylib C host output mismatch: '$DYN_OUT'" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 4. Direct Mach-O emission for ios_arm64 / ios_sim_arm64 (zero assembler, all hosts)
#    + macOS cross-target checks (amd64_apple --emit-obj + Xcode iOS/iOS-sim link)
# ---------------------------------------------------------------------------
echo "=== P29-A [4/4] Direct iOS Mach-O & platform cross-target verification ==="

check_ios_macho() {
  obj_path="$1"
  exp_plat="$2"
  exp_ver="$3"
  python3 -S - "$obj_path" "$exp_plat" "$exp_ver" <<'PYEOF'
import struct, sys
path, exp_plat, exp_ver = sys.argv[1], int(sys.argv[2]), sys.argv[3]
parts = [int(x) for x in exp_ver.split('.')]
while len(parts) < 3:
    parts.append(0)
exp_minos = (parts[0] << 16) | (parts[1] << 8) | parts[2]
data = open(path, 'rb').read()
magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack_from('<IIIIIIII', data, 0)
assert magic == 0xfeedfacf, f"{path}: bad magic {magic:#x}"
assert cputype == 0x0100000c, f"{path}: bad cputype {cputype:#x}"
assert filetype == 1, f"{path}: bad filetype {filetype}"
assert (flags & 0x2000) != 0, f"{path}: missing MH_SUBSECTIONS_VIA_SYMBOLS"
off = 32
found = False
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from('<II', data, off)
    if cmd == 0x32:  # LC_BUILD_VERSION
        plat, minos, sdk, ntools = struct.unpack_from('<IIII', data, off + 8)
        assert plat == exp_plat, f"{path}: platform {plat} != {exp_plat}"
        assert minos == exp_minos, f"{path}: minos {minos:#x} != {exp_minos:#x}"
        assert sdk == 0, f"{path}: expected sdk=0 (n/a), got {sdk:#x}"
        assert ntools == 0, f"{path}: expected ntools=0, got {ntools}"
        found = True
    off += cmdsize
assert found, f"{path}: missing LC_BUILD_VERSION"
PYEOF
}

# Verify single-file direct Mach-O emission for ios_arm64 and ios_sim_arm64 with
# CC=/nonexistent-cc-must-not-run (proves zero external assembler / clang).
IOS_O_16="$TMP_DIR/kernel_ios16.o"
IOS_O_174="$TMP_DIR/kernel_ios174.o"
IOSSIM_O_16="$TMP_DIR/kernel_iossim16.o"
IOSSIM_O_1821="$TMP_DIR/kernel_iossim1821.o"

IOS_PIDS=""
IOS_LOGS=""
(
  env -u PION_IOS_DEPLOYMENT_TARGET -u IPHONEOS_DEPLOYMENT_TARGET \
    CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
    "$PIONC" build --target ios_arm64 --emit-obj "$IOS_O_16" "$TMP_DIR/kernel.pion" &&
  check_ios_macho "$IOS_O_16" 2 16.0
) > "$TMP_DIR/ios_16.log" 2>&1 &
IOS_PIDS="$IOS_PIDS $!"; IOS_LOGS="$IOS_LOGS $TMP_DIR/ios_16.log"

(
  env -u IPHONEOS_DEPLOYMENT_TARGET \
    PION_IOS_DEPLOYMENT_TARGET=17.4 \
    CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
    "$PIONC" build --target ios_arm64 --emit-obj "$IOS_O_174" "$TMP_DIR/kernel.pion" &&
  check_ios_macho "$IOS_O_174" 2 17.4
) > "$TMP_DIR/ios_174.log" 2>&1 &
IOS_PIDS="$IOS_PIDS $!"; IOS_LOGS="$IOS_LOGS $TMP_DIR/ios_174.log"

(
  env -u PION_IOS_DEPLOYMENT_TARGET -u IPHONEOS_DEPLOYMENT_TARGET \
    CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
    "$PIONC" build --target ios_sim_arm64 --emit-obj "$IOSSIM_O_16" "$TMP_DIR/kernel.pion" &&
  check_ios_macho "$IOSSIM_O_16" 7 16.0
) > "$TMP_DIR/iossim_16.log" 2>&1 &
IOS_PIDS="$IOS_PIDS $!"; IOS_LOGS="$IOS_LOGS $TMP_DIR/iossim_16.log"

(
  env -u PION_IOS_DEPLOYMENT_TARGET \
    IPHONEOS_DEPLOYMENT_TARGET=18.2.1 \
    CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
    "$PIONC" build --target ios_sim_arm64 --emit-obj "$IOSSIM_O_1821" "$TMP_DIR/kernel.pion" &&
  check_ios_macho "$IOSSIM_O_1821" 7 18.2.1
) > "$TMP_DIR/iossim_1821.log" 2>&1 &
IOS_PIDS="$IOS_PIDS $!"; IOS_LOGS="$IOS_LOGS $TMP_DIR/iossim_1821.log"

# Malformed iOS deployment target MUST fail fast instead of silently writing 16.0.
if env -u IPHONEOS_DEPLOYMENT_TARGET PION_IOS_DEPLOYMENT_TARGET=garbage \
  CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target ios_arm64 --emit-obj "$TMP_DIR/kernel_bad.o" "$TMP_DIR/kernel.pion" 2>/dev/null; then
  wait_bg_logs "$IOS_PIDS" "$IOS_LOGS" || true
  echo "FAIL: malformed PION_IOS_DEPLOYMENT_TARGET=garbage unexpectedly succeeded" >&2
  exit 1
fi
wait_bg_logs "$IOS_PIDS" "$IOS_LOGS" || exit 1
echo "  [direct Mach-O OK] ios_arm64 (16.0, 17.4) & ios_sim_arm64 (16.0, 18.2.1) with CC=/nonexistent + bad-ver rejected"

# Verify multi-package parallel workspace (--jobs 2, DrvWsQbeOverlap + --obj-batch)
# direct Mach-O emission for ios_arm64 with zero external assembler.
IOS_WS="$TMP_DIR/ios_ws"
mkdir -p "$IOS_WS/dep/src" "$IOS_WS/app/src"
cat > "$IOS_WS/pion.toml" <<'EOF'
[workspace]
members = ["dep", "app"]
EOF
cat > "$IOS_WS/dep/pion.toml" <<'EOF'
[package]
name = "ios_dep"
version = "0.1.0"
EOF
cat > "$IOS_WS/dep/src/lib.pion" <<'EOF'
pub fn helper(x : Int64) -> Int64 { x * 3L + 1L }
EOF
cat > "$IOS_WS/app/pion.toml" <<'EOF'
[package]
name = "ios_app"
version = "0.1.0"

[dependencies]
ios_dep = { path = "../dep" }
EOF
cat > "$IOS_WS/app/src/lib.pion" <<'EOF'
import "ios_dep"

pub extern "C" fn ios_ws_calc(x : Int64) -> Int64 = "ios_ws_calc" {
  ios_dep::helper(x) + 10L
}
EOF
IOS_WS_LIB="$TMP_DIR/libios_ws.a"
env -u IPHONEOS_DEPLOYMENT_TARGET \
  PION_IOS_DEPLOYMENT_TARGET=17.4 \
  CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target ios_arm64 --jobs 2 --emit-staticlib "$IOS_WS_LIB" "$IOS_WS/app"
IOS_WS_EXT="$TMP_DIR/ios_ws_ext"
mkdir -p "$IOS_WS_EXT"
(cd "$IOS_WS_EXT" && ar x "$IOS_WS_LIB")
IOS_WS_COUNT=0
for o in "$IOS_WS_EXT"/*.o; do
  [ -f "$o" ] || continue
  check_ios_macho "$o" 2 17.4
  IOS_WS_COUNT=$((IOS_WS_COUNT + 1))
done
if [ "$IOS_WS_COUNT" -lt 2 ]; then
  echo "FAIL: expected >= 2 Mach-O members in $IOS_WS_LIB, got $IOS_WS_COUNT" >&2
  exit 1
fi
echo "  [direct Mach-O ws OK] ios_arm64 --jobs 2 staticlib ($IOS_WS_COUNT members, platform=IOS minos=17.4)"

# The rest reads only inputs written above. On Darwin e2e_pair runs it as two
# halves side by side (serially elsewhere): the amd64_apple object and iOS
# Simulator Xcode checks, and the iOS device Xcode link then sections 5-7.
# Both halves keep this script's TMP_DIR and CAS_DIR: their file names differ.
apple_sdk_cases() {
TMP_DIR="$P29A_TMP_DIR"
if [ "$UNAME_S" = "Darwin" ]; then
  AMD64_O="$TMP_DIR/kernel_amd64_apple.o"
  PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --target amd64_apple --emit-obj "$AMD64_O" "$TMP_DIR/kernel.pion"
  AMD64_FILE=$(file "$AMD64_O")
  echo "  amd64_apple --emit-obj -> $AMD64_FILE"
  printf '%s' "$AMD64_FILE" | grep -q 'Mach-O 64-bit object x86_64' || {
    echo "FAIL: amd64_apple --emit-obj did not produce Mach-O 64-bit object x86_64" >&2
    exit 1
  }

  IOS_SIM_SDK=$(xcrun --sdk iphonesimulator --show-sdk-path 2>/dev/null || true)
  if [ -n "$IOS_SIM_SDK" ] && [ -d "$IOS_SIM_SDK" ]; then
    IOS_LIB="$TMP_DIR/libdemo_iossim.a"
    env -u PION_IOS_DEPLOYMENT_TARGET -u IPHONEOS_DEPLOYMENT_TARGET \
      PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --target ios_sim_arm64 --emit-staticlib "$IOS_LIB" "$PKG_DIR"
    IOS_LIPO=$(lipo -info "$IOS_LIB" 2>&1 || file "$IOS_LIB")
    echo "  ios_sim_arm64 --emit-staticlib -> $IOS_LIPO"
    printf '%s' "$IOS_LIPO" | grep -qi 'arm64' || {
      echo "FAIL: ios_sim_arm64 staticlib missing arm64 architecture" >&2
      exit 1
    }

    IOS_RT_O="$TMP_DIR/pion_rt_iossim.o"
    xcrun --sdk iphonesimulator clang \
      -target arm64-apple-ios16.0-simulator \
      -isysroot "$IOS_SIM_SDK" \
      -std=c11 -O2 -fno-asynchronous-unwind-tables -Wall -Wextra -Werror \
      -c "$ROOT_DIR/runtime/pion_rt.c" -o "$IOS_RT_O"
    IOS_RT_FILE=$(file "$IOS_RT_O")
    echo "  pion_rt.c (ios_sim_arm64) -> $IOS_RT_FILE"
    printf '%s' "$IOS_RT_FILE" | grep -q 'Mach-O 64-bit object arm64' || {
      echo "FAIL: pion_rt.c ios_sim_arm64 did not produce Mach-O 64-bit object arm64" >&2
      exit 1
    }

    # Link direct-emitted ios_sim_arm64 staticlib + pion_rt into a real iOS Simulator dylib
    IOS_SIM_DYLIB="$TMP_DIR/libdemo_iossim.dylib"
    IOS_SIM_LDERR="$TMP_DIR/iossim_ld.err"
    xcrun --sdk iphonesimulator clang \
      -arch arm64 -mios-simulator-version-min=16.0 -isysroot "$IOS_SIM_SDK" \
      -dynamiclib -Wl,-all_load "$IOS_LIB" "$IOS_RT_O" -o "$IOS_SIM_DYLIB" 2>"$IOS_SIM_LDERR"
    if grep -q 'ld: warning:' "$IOS_SIM_LDERR"; then
      echo "FAIL: unexpected ld warning linking ios_sim_arm64 direct Mach-O:" >&2
      cat "$IOS_SIM_LDERR" >&2
      exit 1
    fi
    # Exercise the driver's runtime archiver on both a miss and a hit.
    # Apple ar prints usage on --version, even when the actual build succeeds.
    echo 'pub extern "C" fn add1(x : Int) -> Int { x + 1 }' > "$TMP_DIR/add1.pion"
    for step in cold warm; do
      err="$TMP_DIR/iossim_ar_$step.err"
      env -u PION_RT_LIB -u CC AR=/usr/bin/ar PION_CACHE_DIR="$TMP_DIR/iossim_cas" \
        "$PIONC" build --release --target ios_sim_arm64 --emit-cdylib "$TMP_DIR/add1.dylib" \
        "$TMP_DIR/add1.pion" 2>"$err" || { cat "$err" >&2; exit 1; }
      cat "$err" >&2
      if grep -Eq '^usage:[[:space:]]+ar[[:space:]]' "$err"; then
        echo "FAIL: Apple ar usage on $step iOS build" >&2
        exit 1
      fi
      [ -s "$TMP_DIR/add1.dylib" ]
    done
    # Verify PION_NO_DIRECT_OBJ=1 fallback also works in the same CAS without colliding.
    IOSSIM_FALLBACK_O="$TMP_DIR/kernel_iossim_nodir.o"
    env -u PION_IOS_DEPLOYMENT_TARGET -u IPHONEOS_DEPLOYMENT_TARGET \
      PION_NO_DIRECT_OBJ=1 PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
      "$PIONC" build --target ios_sim_arm64 --emit-obj "$IOSSIM_FALLBACK_O" "$TMP_DIR/kernel.pion"
    check_ios_macho "$IOSSIM_FALLBACK_O" 7 16.0
    echo "  [Xcode link OK] ios_sim_arm64 dylib ($(wc -c < "$IOS_SIM_DYLIB" | tr -d ' ') B, 0 ld warnings) + PION_NO_DIRECT_OBJ=1 fallback OK"
  elif [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "FAIL: iOS Simulator SDK missing on macOS GitHub Actions runner" >&2
    exit 1
  else
    echo "  NOTE: iOS Simulator SDK not installed; skipping ios_sim_arm64 Xcode link check"
  fi
else
  echo "  NOTE: non-macOS host ($UNAME_S); skipping Apple amd64_apple / Xcode SDK link checks"
fi
}

ios_device_cases() {
TMP_DIR="$P29A_TMP_DIR"
if [ "$UNAME_S" = "Darwin" ]; then
  IOS_DEV_SDK=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)
  if [ -n "$IOS_DEV_SDK" ] && [ -d "$IOS_DEV_SDK" ]; then
    IOS_DEV_LIB="$TMP_DIR/libdemo_iosdev.a"
    env -u PION_IOS_DEPLOYMENT_TARGET -u IPHONEOS_DEPLOYMENT_TARGET \
      PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --target ios_arm64 --emit-staticlib "$IOS_DEV_LIB" "$PKG_DIR"
    IOS_DEV_RT_O="$TMP_DIR/pion_rt_iosdev.o"
    xcrun --sdk iphoneos clang \
      -target arm64-apple-ios16.0 \
      -isysroot "$IOS_DEV_SDK" \
      -std=c11 -O2 -fno-asynchronous-unwind-tables -Wall -Wextra -Werror \
      -c "$ROOT_DIR/runtime/pion_rt.c" -o "$IOS_DEV_RT_O"
    IOS_DEV_DYLIB="$TMP_DIR/libdemo_iosdev.dylib"
    IOS_DEV_LDERR="$TMP_DIR/iosdev_ld.err"
    xcrun --sdk iphoneos clang \
      -arch arm64 -miphoneos-version-min=16.0 -isysroot "$IOS_DEV_SDK" \
      -dynamiclib -Wl,-all_load "$IOS_DEV_LIB" "$IOS_DEV_RT_O" -o "$IOS_DEV_DYLIB" 2>"$IOS_DEV_LDERR"
    if grep -q 'ld: warning:' "$IOS_DEV_LDERR"; then
      echo "FAIL: unexpected ld warning linking ios_arm64 direct Mach-O:" >&2
      cat "$IOS_DEV_LDERR" >&2
      exit 1
    fi
    echo "  [Xcode link OK] ios_arm64 dylib ($(wc -c < "$IOS_DEV_DYLIB" | tr -d ' ') B, 0 ld warnings)"
  elif [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    echo "FAIL: iOS Device SDK missing on macOS GitHub Actions runner" >&2
    exit 1
  else
    echo "  NOTE: iOS Device SDK not installed; skipping ios_arm64 Xcode link check"
  fi
fi
}

fi

cross_cases() {
TMP_DIR="$P29A_TMP_DIR"
if [ "$HOST_CHECKS" = 1 ]; then
  ios_device_cases
fi

# ---------------------------------------------------------------------------
# 5. Direct ELF64 AArch64 emission for arm64 / android_arm64 (zero assembler)
# ---------------------------------------------------------------------------
echo "=== P29-A [5/5] AArch64 ELF (workspace archive=$HOST_CHECKS, standalone objects=$CHECK_OBJECTS) ==="

check_arm64_elf() {
  obj_path="$1"
  exp_hidden="${2:-}"
  exp_default="${3:-}"
  python3 -S - "$obj_path" "$exp_hidden" "$exp_default" <<'PYEOF'
import struct, sys
path, exp_h, exp_d = sys.argv[1], sys.argv[2], sys.argv[3]
data = open(path, 'rb').read()
assert data[:4] == b'\x7fELF', f"{path}: bad ELF magic"
assert data[4] == 2 and data[5] == 1, f"{path}: not ELF64 LE"
e_type, e_machine = struct.unpack_from('<HH', data, 16)
assert e_type == 1, f"{path}: e_type {e_type} != ET_REL"
assert e_machine == 183, f"{path}: e_machine {e_machine} != EM_AARCH64(183)"
e_shoff = struct.unpack_from('<Q', data, 40)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', data, 58)
sh0 = struct.unpack_from('<IIQQQQIIQQ', data, e_shoff)
if e_shnum == 0:
    e_shnum = sh0[5]
if e_shstrndx == 0xffff:
    e_shstrndx = sh0[6]
shdrs = [struct.unpack_from('<IIQQQQIIQQ', data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
shstr_off = shdrs[e_shstrndx][4]
def shname(i):
    p = shstr_off + shdrs[i][0]
    return data[p:data.index(0, p)].decode()
names = [shname(i) for i in range(e_shnum)]
assert '.note.GNU-stack' in names, f"{path}: missing .note.GNU-stack"
assert any(n.startswith('.text.') for n in names), f"{path}: missing per-fn .text.* section"
symtab_i = next(i for i, s in enumerate(shdrs) if s[1] == 2)
strtab_off = shdrs[shdrs[symtab_i][6]][4]
sym_off, sym_sz = shdrs[symtab_i][4], shdrs[symtab_i][5]
syms = {}
for p in range(sym_off, sym_off + sym_sz, 24):
    st_name, st_info, st_other, st_shndx, st_val, st_size = struct.unpack_from('<IBBHQQ', data, p)
    sp = strtab_off + st_name
    sn = data[sp:data.index(0, sp)].decode()
    syms[sn] = (st_info >> 4, st_info & 0xf, st_other & 3, st_shndx, st_size)
if exp_h:
    for nm in exp_h.split(','):
        assert nm in syms, f"{path}: missing hidden symbol {nm}"
        bind, typ, vis, shndx, sz = syms[nm]
        assert bind == 1 and typ == 2 and vis == 2 and sz > 0, f"{path}: {nm} bad attrs {syms[nm]}"
if exp_d:
    for nm in exp_d.split(','):
        assert nm in syms, f"{path}: missing default symbol {nm}"
        bind, typ, vis, shndx, sz = syms[nm]
        assert bind == 1 and typ == 2 and vis == 0 and sz > 0, f"{path}: {nm} bad attrs {syms[nm]}"
PYEOF
}

if [ "$CHECK_OBJECTS" = 1 ]; then
cat > "$TMP_DIR/elf_kernel.pion" <<'EOF'
pub fn internal_helper(a : Int64, b : Int64) -> Int64 { a + b }
pub extern "C" fn elf_api_calc(a : Int64, b : Int64) -> Int64 = "elf_api_calc" {
  internal_helper(a * b, 7L)
}
pub fn main(world : World) -> Int {
  io_println(world, elf_api_calc(6L, 7L).to_string())
  0
}
EOF

ARM64_ELF_O="$TMP_DIR/elf_kernel_arm64.o"
ANDROID_ARM64_ELF_O="$TMP_DIR/elf_kernel_android_arm64.o"

CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target arm64 --emit-obj "$ARM64_ELF_O" "$TMP_DIR/elf_kernel.pion"
check_arm64_elf "$ARM64_ELF_O" "pion_fn_internal_helper" "elf_api_calc"

CC=/nonexistent-cc-must-not-run PION_ANDROID_CC=/nonexistent-ndk-clang-must-not-run \
  PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target android_arm64 --emit-obj "$ANDROID_ARM64_ELF_O" "$TMP_DIR/elf_kernel.pion"
check_arm64_elf "$ANDROID_ARM64_ELF_O" "pion_fn_internal_helper" "elf_api_calc"
echo "  [direct ELF64 OK] arm64 & android_arm64 --emit-obj with CC=/nonexistent (STV_HIDDEN/DEFAULT + .note.GNU-stack)"
fi

if [ "$HOST_CHECKS" = 1 ]; then
# Keep the Darwin AR override below and the archiver used again in section 7.
FAKE_AND_DIR="$TMP_DIR/fake_android_rt"
mkdir -p "$FAKE_AND_DIR"
# A stand-in for llvm-ar emitting a portable GNU ar archive (Apple `ar rcs` runs
# Apple `ranlib`, which strips non-Mach-O ELF members on macOS).
cat > "$FAKE_AND_DIR/llvm-ar" <<'EOF'
#!/bin/sh
set -eu
if [ "$1" = --format=gnu ]; then shift; fi
shift
OUT="$1"
shift
python3 -S - "$OUT" "$@" <<'PY'
import os, sys
out, files = sys.argv[1], sys.argv[2:]
buf = bytearray(b'!<arch>\n')
long_names = bytearray()
entries = []
for p in files:
    base = os.path.basename(p)
    if len(base) <= 15:
        entries.append(((base + '/').ljust(16), p))
    else:
        off = len(long_names)
        long_names.extend((base + '/\n').encode('ascii'))
        entries.append((f'/{off}'.ljust(16), p))
if long_names:
    raw_len = len(long_names)
    buf.extend(f"{'//':<16}{'0':<12}{'0':<6}{'0':<6}{'0':<8}{raw_len:<10}`\n".encode('ascii'))
    buf.extend(long_names)
    if raw_len & 1:
        buf.append(10)
for name, p in entries:
    data = open(p, 'rb').read()
    hdr = f"{name}{'0':<12}{'0':<6}{'0':<6}{'100644':<8}{len(data):<10}`\n".encode('ascii')
    buf.extend(hdr)
    buf.extend(data)
    if len(data) & 1:
        buf.append(10)
open(out, 'wb').write(buf)
PY
EOF
chmod +x "$FAKE_AND_DIR/llvm-ar"

# Multi-package parallel workspace (--jobs 2, DrvWsQbeOverlap + --obj-batch) with zero assembler.
ELF_WS_CAS="$TMP_DIR/elf_ws_cas"
mkdir -p "$ELF_WS_CAS"
ELF_WS_LIB="$TMP_DIR/libelf_ws.a"
(
  # Direct ELF emission needs no installed cross toolchain on macOS.
  if [ "$UNAME_S" = Darwin ]; then export AR="$FAKE_AND_DIR/llvm-ar"; fi
  CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$ELF_WS_CAS" \
    "$PIONC" build --target arm64 --jobs 2 --emit-staticlib "$ELF_WS_LIB" "$IOS_WS/app"
)
ELF_WS_COUNT=0
for o in "$ELF_WS_CAS"/obj/*.o; do
  [ -f "$o" ] || continue
  check_arm64_elf "$o"
  ELF_WS_COUNT=$((ELF_WS_COUNT + 1))
done
if [ "$ELF_WS_COUNT" -lt 2 ]; then
  echo "FAIL: expected >= 2 ELF64 AArch64 .o files in $ELF_WS_CAS/obj, got $ELF_WS_COUNT" >&2
  exit 1
fi
python3 -S - "$ELF_WS_LIB" "$ELF_WS_CAS"/obj/*.o <<'PY'
import pathlib, sys
archive, *objects = map(pathlib.Path, sys.argv[1:])
data = archive.read_bytes()
assert data.startswith(b"!<arch>\n")
for obj in objects:
    assert obj.read_bytes() in data, f"missing ELF member: {obj}"
PY
echo "  [direct ELF64 ws OK] arm64 --jobs 2 workspace ($ELF_WS_COUNT .o objects, CC=/nonexistent)"

fi

if [ "$CHECK_OBJECTS" = 1 ]; then
# Direct QBE ELF64 edge verification: vararg (192B), TLS (.tdata/.tbss), common, mapping symbols ($x/$d), and 66K-section SHN_XINDEX.
QBE_BIN="${PION_QBE:-$ROOT_DIR/out/qbe}"
if [ ! -x "$QBE_BIN" ]; then
  echo "FAIL: QBE binary not found at $QBE_BIN (set PION_QBE)" >&2
  exit 1
fi
cat > "$TMP_DIR/a64_edge.ssa" <<'EOF'
thread data $a64_tls_init = align 8 { l 100 }
thread data $a64_tls_zero = align 8 { z 8 }
common data $a64_comm = align 8 { z 16 }
export function l $a64_tls_sum(l %delta) {
@start
	%a =l loadl thread $a64_tls_init
	%b =l loadl thread $a64_tls_zero
	%n =l add %b, %delta
	storel %n, thread $a64_tls_zero
	%r =l add %a, %n
	ret %r
}
export function l $a64_va_sum(w %n, ...) {
@start
	%ap =l alloc8 32
	vastart %ap
	%v0 =l vaarg %ap
	%v1 =l vaarg %ap
	%v2 =l vaarg %ap
	%s0 =l add %v0, %v1
	%s1 =l add %s0, %v2
	ret %s1
}
EOF
"$QBE_BIN" -t arm64 --obj -o "$TMP_DIR/a64_edge.o" "$TMP_DIR/a64_edge.ssa"
check_arm64_elf "$TMP_DIR/a64_edge.o" "" "a64_tls_sum,a64_va_sum"
# Verify AArch64 ELF mapping symbols ($x on executable sections, plus $d+$x around an inline jump table)
cat > "$TMP_DIR/a64_jtbl.pion" <<'EOF'
pub extern "C" fn a64_jtbl_map(k : Int, first : Int) -> Int = "a64_jtbl_map" {
  // Keep the jump table dynamic so the constant-table pass cannot replace it.
  match k {
    0 => first
    1 => 20
    2 => 30
    3 => 40
    4 => 50
    5 => 60
    6 => 70
    7 => 80
    _ => 99
  }
}
EOF
CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target arm64 --emit-obj "$TMP_DIR/a64_jtbl.o" "$TMP_DIR/a64_jtbl.pion"
python3 -S - "$TMP_DIR/a64_edge.o" "$TMP_DIR/a64_jtbl.o" <<'PYEOF'
import struct, sys
def count_maps(path):
    buf = open(path, 'rb').read()
    e_shoff = struct.unpack_from('<Q', buf, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', buf, 58)
    shdrs = [struct.unpack_from('<IIQQQQIIQQ', buf, e_shoff + i*e_shentsize) for i in range(e_shnum)]
    sym_sh = [s for s in shdrs if s[1] == 2][0]
    first_global = sym_sh[7]
    str_sh = shdrs[sym_sh[6]]
    strtab = buf[str_sh[4]:str_sh[4]+str_sh[5]]
    def rstr(off): return strtab[off:strtab.index(b'\x00', off)].decode()
    maps = {}
    for idx, o in enumerate(range(sym_sh[4], sym_sh[4]+sym_sh[5], 24)):
        st_name, st_info, st_other, st_shndx, st_val, st_sz = struct.unpack_from('<IBBHQQ', buf, o)
        nm = rstr(st_name)
        if nm in ('$x', '$d'):
            assert idx < first_global and (st_info >> 4) == 0 and (st_info & 0xf) == 0
            maps.setdefault(st_shndx, []).append((st_val, nm))
    return maps
m_edge = count_maps(sys.argv[1])
assert sum(1 for v in m_edge.values() if (0, '$x') in v) >= 2, m_edge
m_jtbl = count_maps(sys.argv[2])
found_jtbl_seq = False
for sh, lst in m_jtbl.items():
    lst.sort()
    names = [nm for _, nm in lst]
    if '$x' in names and '$d' in names and names.index('$d') > 0 and names.index('$d') + 1 < len(names) and names[names.index('$d') + 1] == '$x':
        found_jtbl_seq = True
assert found_jtbl_seq, f"expected $x -> $d -> $x jump-table mapping symbols, got {m_jtbl}"
PYEOF
python3 -S - "$QBE_BIN" "$TMP_DIR/a64_big.ssa" "$TMP_DIR/a64_big.o" <<'PYEOF'
import struct, subprocess, sys
qbe, ssa, obj = sys.argv[1], sys.argv[2], sys.argv[3]
with open(ssa, 'w') as f:
    for i in range(66000):
        f.write(f"function w $f{i}() {{\n@s\n\tret {i & 7}\n}}\n")
subprocess.run([qbe, '-t', 'arm64', '--obj', '-o', obj, ssa], check=True)
buf = open(obj, 'rb').read()
e_shoff = struct.unpack_from('<Q', buf, 40)[0]
_, e_shnum, e_shstrndx = struct.unpack_from('<HHH', buf, 58)
sh0 = struct.unpack_from('<IIQQQQIIQQ', buf, e_shoff)
assert e_shnum == 0 and sh0[5] > 66000, f"bad SHN_XINDEX shnum: {e_shnum} / {sh0[5]}"
assert e_shstrndx == 0xffff and sh0[6] > 66000, f"bad SHN_XINDEX shstrndx: {e_shstrndx} / {sh0[6]}"
PYEOF
echo "  [direct ELF64 QBE OK] vararg + TLS (.tdata/.tbss) + common + \$x/\$d mapping symbols + 66K-section SHN_XINDEX"

# Direct QBE ELF64 x86_64 extended section numbering (SHN_XINDEX + SHT_SYMTAB_SHNDX):
# covers >65,280 content sections (both STT_FUNC and private-literal STT_SECTION) plus
# the 0xff00 boundary where .rela.* pushes total_shnum >= 0xff00.
python3 -S - "$QBE_BIN" "$TMP_DIR/x64_big.ssa" "$TMP_DIR/x64_big.o" "$TMP_DIR/x64_edge.ssa" "$TMP_DIR/x64_edge.o" <<'PYEOF'
import struct, subprocess, sys
qbe, big_ssa, big_obj, edge_ssa, edge_obj = sys.argv[1:6]
with open(big_ssa, 'w') as f:
    # Emit 34,000 functions first, then 34,000 private string literals ($pion_cstr_*) so
    # BOTH STT_FUNC and private-literal STT_SECTION symbols cross 0xff00 (SHN_XINDEX).
    for i in range(33999):
        if i == 0:
            f.write('function l $fn_0() {\n@s\n\tret $pion_cstr_0\n}\n')
        elif i == 33998:
            f.write('function l $fn_33998() {\n@s\n\tret $pion_cstr_33999\n}\n')
        else:
            f.write(f'function l $fn_{i}() {{\n@s\n\t%p =l copy $pion_cstr_{i}\n\tret %p\n}}\n')
    for i in range(34000):
        f.write(f'data $pion_cstr_{i} = {{ b "val_{i}", b 0 }}\n')
    for i in range(34000, 35500):
        f.write(f'function w $hi_fn_{i}() {{\n@s\n\tret {i & 7}\n}}\n')
    f.write('export function l $high_export() {\n@s\n\t%r =l call $fn_33998()\n\tret %r\n}\n')
    f.write('''export function w $main() {
@s
\t%a =l call $fn_0()
\t%b =l call $high_export()
\t%c0 =w loadub %a
\t%c1 =w loadub %b
\t%b4 =l add %b, 4
\t%c4 =w loadub %b4
\t%b8 =l add %b, 8
\t%c8 =w loadub %b8
\t%ok1 =w ceqw %c0, 118
\t%ok2 =w ceqw %c1, 118
\t%ok3 =w ceqw %c4, 51
\t%ok4 =w ceqw %c8, 57
\t%s1 =w and %ok1, %ok2
\t%s2 =w and %ok3, %ok4
\t%ok =w and %s1, %s2
\t%rc =w sub 1, %ok
\tret %rc
}
''')
subprocess.run([qbe, '-t', 'amd64_sysv', '--obj', '-o', big_obj, big_ssa], check=True)
buf = open(big_obj, 'rb').read()
e_shoff = struct.unpack_from('<Q', buf, 40)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', buf, 58)
sh0 = struct.unpack_from('<IIQQQQIIQQ', buf, e_shoff)
total_shnum, shstr_idx = sh0[5], sh0[6]
assert e_shnum == 0 and total_shnum > 100000, f"bad amd64 SHN_XINDEX shnum: {e_shnum} / {total_shnum}"
assert e_shstrndx == 0xffff and shstr_idx > 100000, f"bad amd64 SHN_XINDEX shstrndx: {e_shstrndx} / {shstr_idx}"
symtab_idx = None
sym_sh = xsh_sh = None
for idx in range(total_shnum):
    sh = struct.unpack_from('<IIQQQQIIQQ', buf, e_shoff + idx * e_shentsize)
    if sh[1] == 2:
        symtab_idx, sym_sh = idx, sh
    elif sh[1] == 18:
        xsh_sh = sh
assert sym_sh is not None and xsh_sh is not None, "missing SHT_SYMTAB or SHT_SYMTAB_SHNDX"
assert xsh_sh[6] == symtab_idx and xsh_sh[9] == 4, f"bad SHT_SYMTAB_SHNDX link/entsize: {xsh_sh}"
n_syms = sym_sh[5] // 24
assert xsh_sh[5] == n_syms * 4, f"xshndx size mismatch: {xsh_sh[5]} vs {n_syms * 4}"
hi_func = hi_sec = 0
for si in range(n_syms):
    _, st_info, _, st_shndx, _, _ = struct.unpack_from('<IBBHQQ', buf, sym_sh[4] + si * 24)
    xv = struct.unpack_from('<I', buf, xsh_sh[4] + si * 4)[0]
    if st_shndx == 0xffff:
        assert 0xff00 <= xv < total_shnum, f"invalid xshndx[{si}]={xv}"
        st_type = st_info & 0xf
        if st_type == 2:
            hi_func += 1
        elif st_type == 3:
            hi_sec += 1
assert hi_func > 1000, f"expected >1000 high-index STT_FUNC symbols, got {hi_func}"
assert hi_sec > 1000, f"expected >1000 high-index STT_SECTION private-literal symbols, got {hi_sec}"

# Exact mixed boundary: content sections < 0xff00, .rela.* pushes pre-xindex shndx to
# exactly 0xff00 so e_shnum == 0 (sh0.sh_size == 0xff01) while .shstrtab is at 0xfefe
# (un-escaped e_shstrndx == 0xfefe, sh0.sh_link == 0), .llvm_addrsig (linked to
# .symtab) at 0xfeff and .symtab_shndx at 0xff00.
with open(edge_ssa, 'w') as f:
    f.write('function w $helper() {\n@s\n\tret 0\n}\n')
    for i in range(32635):
        f.write(f'function w $ef_{i}() {{\n@s\n\t%r =w call $helper()\n\tret %r\n}}\n')
    f.write('export function w $main() {\n@s\n\t%r =w call $ef_32634()\n\tret %r\n}\n')
subprocess.run([qbe, '-t', 'amd64_sysv', '--obj', '-o', edge_obj, edge_ssa], check=True)
ebuf = open(edge_obj, 'rb').read()
esh_off = struct.unpack_from('<Q', ebuf, 40)[0]
esh_entsz, esh_num, esh_str = struct.unpack_from('<HHH', ebuf, 58)
esh0 = struct.unpack_from('<IIQQQQIIQQ', ebuf, esh_off)
assert esh_num == 0 and esh0[5] == 0xff01, f"bad edge SHN_XINDEX shnum: {esh_num} / {esh0[5]}"
assert esh_str == 0xfefe and esh0[6] == 0, f"bad mixed edge e_shstrndx/sh0.sh_link: {esh_str:#x} / {esh0[6]}"
esh_sig = struct.unpack_from('<IIQQQQIIQQ', ebuf, esh_off + 0xfeff * esh_entsz)
esh_last = struct.unpack_from('<IIQQQQIIQQ', ebuf, esh_off + 0xff00 * esh_entsz)
assert esh_sig[1] == 0x6fff4c03 and esh_sig[6] == esh_last[6], f"expected SHT_LLVM_ADDRSIG linked to .symtab at 0xfeff, got type {esh_sig[1]:#x} link {esh_sig[6]}"
assert esh_last[1] == 18, f"expected SHT_SYMTAB_SHNDX(18) at 0xff00, got type {esh_last[1]}"
PYEOF
if [ "$UNAME_S" = "Linux" ] && [ "$(uname -m)" = "x86_64" ]; then
  "$CC_BIN" -Wl,--gc-sections "$TMP_DIR/x64_big.o" -o "$TMP_DIR/x64_big_bin"
  "$TMP_DIR/x64_big_bin"
  X64_BIG_SZ=$(wc -c < "$TMP_DIR/x64_big_bin")
  if [ "$X64_BIG_SZ" -gt 262144 ]; then
    echo "FAIL: amd64 SHN_XINDEX --gc-sections did not reclaim dead functions/literals ($X64_BIG_SZ B)" >&2
    exit 1
  fi
  "$CC_BIN" -Wl,--gc-sections "$TMP_DIR/x64_edge.o" -o "$TMP_DIR/x64_edge_bin"
  "$TMP_DIR/x64_edge_bin"
  echo "  [native Linux x86_64 ELF64 SHN_XINDEX link+run+GC OK] big_bin=${X64_BIG_SZ}B"
fi
echo "  [direct ELF64 amd64_sysv QBE OK] 100K-section + 0xff00-boundary SHN_XINDEX"

# On native Linux AArch64, link and execute the direct-emitted vararg + TLS object with C!
if [ "$UNAME_S" = "Linux" ] && { [ "$UNAME_M" = "aarch64" ] || [ "$UNAME_M" = "arm64" ]; }; then
  cat > "$TMP_DIR/a64_edge_main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
extern int64_t a64_tls_sum(int64_t delta);
extern int64_t a64_va_sum(int n, ...);
int main(void) {
    int64_t t1 = a64_tls_sum(7);
    int64_t t2 = a64_tls_sum(5);
    int64_t va = a64_va_sum(3, (int64_t)10, (int64_t)20, (int64_t)12);
    printf("tls=%lld,%lld va=%lld\n", (long long)t1, (long long)t2, (long long)va);
    return (t1 == 107 && t2 == 112 && va == 42) ? 0 : 1;
}
EOF
  "$CC_BIN" -O2 "$TMP_DIR/a64_edge_main.c" "$TMP_DIR/a64_edge.o" -o "$TMP_DIR/a64_edge_bin"
  EDGE_OUT=$("$TMP_DIR/a64_edge_bin")
  echo "  [native aarch64 exec OK] $EDGE_OUT"
fi

echo "=== P29-A [6/6] Direct PE/COFF x64 (amd64_win) & ELF64 x86_64 (android_x64, zero-CC) ==="
AMD64_WIN_O="$TMP_DIR/kernel_amd64_win.obj"
AMD64_WIN_SEH_O="$TMP_DIR/kernel_amd64_win_seh.obj"
ANDROID_X64_O="$TMP_DIR/kernel_android_x64.o"
PION_WIN_ABI=mingw CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target amd64_win --emit-obj "$AMD64_WIN_O" "$TMP_DIR/kernel.pion"
PION_WIN_ABI=msvc CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target amd64_win --emit-obj "$AMD64_WIN_SEH_O" "$TMP_DIR/kernel.pion"
CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target android_x64 --emit-obj "$ANDROID_X64_O" "$TMP_DIR/kernel.pion"

python3 -S - "$AMD64_WIN_O" "$AMD64_WIN_SEH_O" "$ANDROID_X64_O" <<'PYEOF'
import struct, sys

def check_coff_x64(path, expect_seh):
    buf = open(path, 'rb').read()
    mach, nsecs, ts, ptr_sym, nsyms, opt_sz, chars = struct.unpack_from('<HHIIIHH', buf, 0)
    assert mach == 0x8664, f"{path}: expected IMAGE_FILE_MACHINE_AMD64 (0x8664), got 0x{mach:x}"
    secs = []
    for i in range(nsecs):
        o = 20 + opt_sz + i * 40
        nm = buf[o:o+8].rstrip(b'\x00').decode('latin1')
        secs.append(nm)
    has_pdata = '.pdata' in secs
    has_xdata = '.xdata' in secs
    if expect_seh:
        assert has_pdata and has_xdata, f"{path}: expected .pdata/.xdata, got {secs}"
    else:
        assert not has_pdata and not has_xdata, f"{path}: unexpected .pdata/.xdata without --seh: {secs}"

check_coff_x64(sys.argv[1], False)
check_coff_x64(sys.argv[2], True)

# Verify android_x64 ELF64 (EM_X86_64=62, .note.GNU-stack, STV_DEFAULT export + STV_HIDDEN internal)
buf = open(sys.argv[3], 'rb').read()
assert buf[:4] == b'\x7fELF' and buf[4] == 2 and buf[5] == 1, "bad ELF64 header"
e_type, e_machine = struct.unpack_from('<HH', buf, 16)
assert e_type == 1 and e_machine == 62, f"expected ET_REL EM_X86_64(62), got ({e_type}, {e_machine})"
e_shoff = struct.unpack_from('<Q', buf, 40)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', buf, 58)
shdrs = [struct.unpack_from('<IIQQQQIIQQ', buf, e_shoff + i*e_shentsize) for i in range(e_shnum)]
shstr = buf[shdrs[e_shstrndx][4]:shdrs[e_shstrndx][4]+shdrs[e_shstrndx][5]]
def rstr(tab, off): return tab[off:tab.index(b'\x00', off)].decode()
snames = {rstr(shstr, s[0]) for s in shdrs}
assert '.note.GNU-stack' in snames, "android_x64 ELF missing .note.GNU-stack"
sym_sh = [s for s in shdrs if s[1] == 2][0]
str_sh = shdrs[sym_sh[6]]
strtab = buf[str_sh[4]:str_sh[4]+str_sh[5]]
vis = {}
for o in range(sym_sh[4], sym_sh[4]+sym_sh[5], 24):
    st_name, st_info, st_other, st_shndx, st_val, st_sz = struct.unpack_from('<IBBHQQ', buf, o)
    vis[rstr(strtab, st_name)] = (st_info >> 4, st_other & 3)
assert vis.get('pion_add_mul') == (1, 0), f"expected global DEFAULT pion_add_mul, got {vis.get('pion_add_mul')}"
assert vis.get('pion_fn_main') == (1, 2), f"expected global HIDDEN pion_fn_main, got {vis.get('pion_fn_main')}"
PYEOF
echo "  [direct COFF/ELF64 OK] amd64_win (mingw 0 .pdata, msvc .pdata+.xdata) & android_x64 (EM_X86_64) with CC=/nonexistent"

# Verify x86-64 direct encoder branch relaxation inside loop+jump-table functions (both ELF64 & COFF)
# and updated `qbe -h` target listing.
"$QBE_BIN" -h 2>&1 | grep -q 'amd64_win' || {
  echo "FAIL: qbe -h missing amd64_win in --obj description" >&2
  exit 1
}
cat > "$TMP_DIR/x64_jtbl_loop.pion" <<'EOF'
pub extern "C" fn x64_jtbl_loop(n : Int) -> Int = "x64_jtbl_loop" {
  let mut acc : Int = 0
  let mut i : Int = 0
  while i < n {
    let k : Int = i % 10
    acc = match k {
      0 => acc + 11 + i
      1 => acc + 23 + i
      2 => acc + 37 + i
      3 => acc + 41 + i
      4 => acc + 53 + i
      5 => acc + 67 + i
      6 => acc + 71 + i
      7 => acc + 83 + i
      _ => acc + 97 + i
    }
    i = i + 1
  }
  acc
}
EOF
X64_JT_ELF="$TMP_DIR/x64_jtbl_loop.o"
X64_JT_WIN="$TMP_DIR/x64_jtbl_loop.obj"
CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target amd64_sysv --emit-obj "$X64_JT_ELF" "$TMP_DIR/x64_jtbl_loop.pion"
PION_WIN_ABI=msvc CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target amd64_win --emit-obj "$X64_JT_WIN" "$TMP_DIR/x64_jtbl_loop.pion"
python3 -S - "$X64_JT_ELF" "$X64_JT_WIN" <<'PYEOF'
import struct, sys

def verify_relaxed_jtbl(code, label):
    # Look for short `jae rel8` (0x73 <disp8>) immediately followed by `leaq disp32(%rip), %r11` (4c 8d 1d <disp32>)
    idx = code.find(b'\x4c\x8d\x1d')
    assert idx >= 2, f"{label}: missing inline jtbl leaq (%rip), %r11"
    assert code[idx - 2] == 0x73, f"{label}: expected relaxed short jae (0x73) before jtbl leaq, got 0x{code[idx-2]:02x}"
    disp = struct.unpack_from('<i', code, idx + 3)[0]
    tbl_base = idx + 7 + disp
    assert tbl_base % 4 == 0 and tbl_base + 8 * 4 <= len(code), f"{label}: bad tbl_base={tbl_base} len={len(code)}"
    for k in range(8):
        off = struct.unpack_from('<i', code, tbl_base + k * 4)[0]
        tgt = tbl_base + off
        assert 0 <= tgt < len(code), f"{label}: jtbl[{k}] target {tgt} out of bounds [0, {len(code)})"

# Extract x64_jtbl_loop .text from ELF64
buf = open(sys.argv[1], 'rb').read()
e_shoff = struct.unpack_from('<Q', buf, 40)[0]
e_shentsize, e_shnum, e_shstrndx = struct.unpack_from('<HHH', buf, 58)
shdrs = [struct.unpack_from('<IIQQQQIIQQ', buf, e_shoff + i*e_shentsize) for i in range(e_shnum)]
shstr = buf[shdrs[e_shstrndx][4]:shdrs[e_shstrndx][4]+shdrs[e_shstrndx][5]]
def rstr(tab, off): return tab[off:tab.index(b'\x00', off)].decode()
elf_code = None
for s in shdrs:
    if rstr(shstr, s[0]) == '.text.x64_jtbl_loop':
        elf_code = buf[s[4]:s[4]+s[5]]
assert elf_code is not None, "ELF missing .text.x64_jtbl_loop"
verify_relaxed_jtbl(elf_code, "amd64_sysv")

# Extract x64_jtbl_loop .text from COFF
cbuf = open(sys.argv[2], 'rb').read()
mach, nsecs, _, symoff, nsyms, opt_sz, _ = struct.unpack_from('<HHIIIHH', cbuf, 0)
strtab_off = symoff + nsyms * 18
def coff_name(b8):
    if b8[:4] == b'\0\0\0\0':
        o = struct.unpack_from('<I', b8, 4)[0]
        return cbuf[strtab_off+o:cbuf.index(b'\0', strtab_off+o)].decode('latin1')
    return b8.rstrip(b'\0').decode('latin1')
secs = [struct.unpack_from('<IIIIHHI', cbuf, 20 + opt_sz + i * 40 + 16) for i in range(nsecs)]
coff_code = None
i = 0
while i < nsyms:
    o = symoff + i * 18
    nm = coff_name(cbuf[o:o+8])
    val, snum, _, cls, naux = struct.unpack_from('<IhHBB', cbuf, o + 8)
    if nm == 'x64_jtbl_loop' and snum > 0:
        sz, raw = secs[snum - 1][0], secs[snum - 1][1]
        coff_code = cbuf[raw:raw+sz]
        break
    i += 1 + naux
assert coff_code is not None, "COFF missing x64_jtbl_loop"
verify_relaxed_jtbl(coff_code, "amd64_win")
PYEOF
if [ "$UNAME_S" = "Linux" ] && [ "$UNAME_M" = "x86_64" ]; then
  cat > "$TMP_DIR/x64_jtbl_main.c" <<'EOF'
#include <stdio.h>
extern int x64_jtbl_loop(int n);
int main(void) {
    /* sum_{i=0..19} (arm(i%10) + i) = 2*(11+23+37+41+53+67+71+83+97+97) + 190 = 1160 + 190 = 1350 */
    int r = x64_jtbl_loop(20);
    printf("x64_jtbl_loop(20)=%d\n", r);
    return r == 1350 ? 0 : 1;
}
EOF
  "$CC_BIN" -O2 "$TMP_DIR/x64_jtbl_main.c" "$X64_JT_ELF" -o "$TMP_DIR/x64_jtbl_bin"
  "$TMP_DIR/x64_jtbl_bin"
fi
echo "  [x86-64 compact/jtbl relax OK] relaxed short jae + aligned inline jtbl verified on ELF64 & COFF"
fi

if [ "$HOST_CHECKS" = 1 ]; then
echo "=== P29-A [7/7] Cross-target PION_RT_LIB arch/ABI validation & auto cross-rt fallback ==="
# 7a. Cross --emit-obj / --emit-staticlib with UNSET PION_RT_LIB must NEVER invoke any C compiler
FAKE_ZERO_LOG="$TMP_DIR/fake_zero_cc.log"
FAKE_ZERO_CC="$TMP_DIR/fake_zero_cc"
cat > "$FAKE_ZERO_CC" <<'EOF'
#!/bin/sh
printf 'INVOKED %s\n' "$*" >> "$FAKE_ZERO_LOG"
exit 99
EOF
chmod +x "$FAKE_ZERO_CC"
: > "$FAKE_ZERO_LOG"
env -u PION_RT_LIB PION_WIN_ABI=mingw FAKE_ZERO_LOG="$FAKE_ZERO_LOG" CC="$FAKE_ZERO_CC" PION_ANDROID_CC="$FAKE_ZERO_CC" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target amd64_win --emit-obj "$TMP_DIR/no_rt_win.obj" "$TMP_DIR/kernel.pion"
env -u PION_RT_LIB FAKE_ZERO_LOG="$FAKE_ZERO_LOG" CC="$FAKE_ZERO_CC" PION_ANDROID_CC="$FAKE_ZERO_CC" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target android_x64 --emit-obj "$TMP_DIR/no_rt_and.o" "$TMP_DIR/kernel.pion"
NO_MAIN_OBJ="$(env -u PION_RT_LIB FAKE_ZERO_LOG="$FAKE_ZERO_LOG" CC="$FAKE_ZERO_CC" PION_ANDROID_CC="$FAKE_ZERO_CC" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target android_x64 --no-main "$TMP_DIR/kernel.pion")"
NO_MAIN_OBJ2="$(env -u PION_RT_LIB FAKE_ZERO_LOG="$FAKE_ZERO_LOG" CC="$FAKE_ZERO_CC" PION_ANDROID_CC="$FAKE_ZERO_CC" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target android_x64 --no-main "$TMP_DIR/kernel.pion")"
env -u PION_RT_LIB FAKE_ZERO_LOG="$FAKE_ZERO_LOG" CC="$FAKE_ZERO_CC" PION_ANDROID_CC="$FAKE_ZERO_CC" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target ios_arm64 --jobs 2 --emit-staticlib "$TMP_DIR/no_rt_ios.a" "$IOS_WS/app"
[ -s "$TMP_DIR/no_rt_win.obj" ] && [ -s "$TMP_DIR/no_rt_and.o" ] && [ -s "$NO_MAIN_OBJ" ] && [ -s "$NO_MAIN_OBJ2" ] && [ -s "$TMP_DIR/no_rt_ios.a" ]
if [ -s "$FAKE_ZERO_LOG" ]; then
  echo "FAIL: cross --emit-obj/--emit-staticlib/--no-main invoked C compiler unexpectedly:" >&2
  cat "$FAKE_ZERO_LOG" >&2
  exit 1
fi

# 7b. Cross --emit-cdylib with mismatched host PION_RT_LIB must skip host archive,
#     auto-build cross runtime via drv_ensure_cross_rt_lib, and link the cross runtime.
FAKE_AND_LOG="$TMP_DIR/fake_android_rt.log"
FAKE_AND_CC="$FAKE_AND_DIR/x86_64-linux-android21-clang"
cat > "$FAKE_AND_CC" <<'EOF'
#!/bin/sh
set -eu
IS_COMPILE=0
IS_SHARED=0
OUT=""
PREV=""
for a in "$@"; do
  if [ -z "$a" ]; then
    echo "FAIL: fake CC received empty argv element" >&2
    exit 2
  fi
  if [ "$PREV" = "-o" ]; then
    OUT="$a"
    PREV=""
    continue
  fi
  case "$a" in
    -c) IS_COMPILE=1 ;;
    -shared) IS_SHARED=1 ;;
    -o) PREV="-o" ;;
    --version) echo "fake-android-clang 1.0"; exit 0 ;;
  esac
done
if [ "$IS_COMPILE" -eq 1 ]; then
  if [ "${FAKE_FAIL_COMPILE:-0}" = "1" ]; then
    exit 1
  fi
  printf 'COMPILE %s\n' "$OUT" >> "$FAKE_AND_LOG"
  # Emit a minimal valid ELF64 EM_X86_64 object carrying NUL-delimited __errno (Android Bionic ABI)
  python3 -S - "$OUT" <<'PY'
import struct, sys
hdr = bytearray(64)
hdr[0:4] = b'\x7fELF'
hdr[4] = 2; hdr[5] = 1; hdr[6] = 1
struct.pack_into('<HH', hdr, 16, 1, 62)
open(sys.argv[1], 'wb').write(bytes(hdr) + b'\x00__errno\x00')
PY
  exit 0
fi
if [ -n "$OUT" ]; then
  printf 'LINK %s\n' "$*" >> "$FAKE_AND_LOG"
  if [ "$IS_SHARED" -eq 1 ]; then
    printf 'fake-so' > "$OUT"
  else
    printf 'fake-bin' > "$OUT"
  fi
  exit 0
fi
exit 1
EOF
chmod +x "$FAKE_AND_CC"
: > "$FAKE_AND_LOG"
FAKE_AND_LOG="$FAKE_AND_LOG" PION_ANDROID_CC="$FAKE_AND_CC" PION_RT_LIB="$RT_LIB" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cross_rt" \
  "$PIONC" build --release --target android_x64 --emit-cdylib "$TMP_DIR/cross_rt1.so" "$TMP_DIR/kernel.pion"
grep -q '^COMPILE ' "$FAKE_AND_LOG" || {
  echo "FAIL: expected mismatched host PION_RT_LIB to trigger drv_ensure_cross_rt_lib compile" >&2
  cat "$FAKE_AND_LOG" >&2
  exit 1
}
LINK_LINE="$(grep '^LINK ' "$FAKE_AND_LOG" | head -n 1)"
case "$LINK_LINE" in
  *"$RT_LIB"*)
    echo "FAIL: host PION_RT_LIB ($RT_LIB) leaked into android_x64 cdylib link: $LINK_LINE" >&2
    exit 1 ;;
  *pion_rt_android_x64_*) ;;
  *)
    echo "FAIL: expected CAS cross runtime pion_rt_android_x64_*.a in link: $LINK_LINE" >&2
    exit 1 ;;
esac

# 7b'. An archiver can succeed yet leave just a BSD index. Never publish
# that result, use it for a link, or let a good cache entry hide a bad AR.
(
  export FAKE_AND_LOG PION_ANDROID_CC="$FAKE_AND_CC" PION_SRC="$ROOT_DIR"
  export PION_CACHE_DIR="$TMP_DIR/cas_cross_rt" AR="$TMP_DIR/index-ar"
  unset PION_RT_LIB
  cat > "$AR" <<'SH'
#!/bin/sh
echo AR >> "$FAKE_AND_LOG"
# BSD extended name (20 bytes), followed by two zero-length tables.
printf '!<arch>\n%-16s%-12s%-6s%-6s%-8s%-10s`\n__.SYMDEF SORTED' '#1/20' 0 0 0 100644 28 > "$2"
printf '\000\000\000\000\000\000\000\000\000\000\000\000' >> "$2"
SH
  chmod +x "$AR"
  build_android() {
    "$PIONC" build --release --target android_x64 "$@" "$TMP_DIR/kernel.pion"
  }
  : > "$FAKE_AND_LOG"
  build_android --emit-obj "$TMP_DIR/only.o"
  [ ! -s "$FAKE_AND_LOG" ] || { echo "FAIL: object-only build touched the runtime"; exit 1; }
  if build_android --emit-staticlib "$TMP_DIR/bad.a" 2>"$TMP_DIR/ar.err"; then
    echo "FAIL: accepted index-only static library"; exit 1
  fi
  [ ! -e "$TMP_DIR/bad.a" ]
  grep -q 'index-ar.*android_x64.*AR=' "$TMP_DIR/ar.err" || { cat "$TMP_DIR/ar.err"; exit 1; }
  # Keep only a host ar reporting success on PATH. Standalone Homebrew
  # llvm-ar installs are also searched by absolute path, so exclude those hosts.
  if [ "$UNAME_S" = Darwin ] && [ ! -x /opt/homebrew/opt/llvm/bin/llvm-ar ] &&
      [ ! -x /usr/local/opt/llvm/bin/llvm-ar ] && [ ! -x /usr/bin/llvm-ar ]; then
    cp "$AR" "$TMP_DIR/ar"
    if env -u AR PATH="$TMP_DIR:/usr/bin:/bin" PION_ZIG="$TMP_DIR/no-zig" CC=/nonexistent \
        "$PIONC" build --target arm64 --emit-staticlib "$TMP_DIR/no-tool.a" "$TMP_DIR/kernel.pion" 2>"$TMP_DIR/ar.err"; then
      echo "FAIL: accepted index-only host ar fallback"; exit 1
    fi
    grep -q 'ar.*arm64.*AR=' "$TMP_DIR/ar.err" || { cat "$TMP_DIR/ar.err"; exit 1; }
  fi
  : > "$FAKE_AND_LOG"
  if build_android --emit-cdylib "$TMP_DIR/bad.so" 2>"$TMP_DIR/ar.err"; then
    echo "FAIL: accepted index-only runtime or reused another AR's library"; exit 1
  fi
  grep -q 'E_CROSS_RUNTIME_BUILD.*index-ar.*android_x64.*AR=' "$TMP_DIR/ar.err" || { cat "$TMP_DIR/ar.err"; exit 1; }
  grep -q '^AR$' "$FAKE_AND_LOG"
  if grep -q '^LINK ' "$FAKE_AND_LOG"; then echo "FAIL: linked invalid archive"; exit 1; fi
  set -- "$PION_CACHE_DIR/obj"/pion_rt_android_x64_*.a
  [ "$#" = 1 ] || { echo "FAIL: published invalid archive"; exit 1; }

  # Corrupt the original cached archive with a GNU index; repair once, then hit.
  printf '!<arch>\n%-16s%-12s%-6s%-6s%-8s%-10s`\n\000\000\000\000' / 0 0 0 100644 4 > "$1"
  unset AR
  : > "$FAKE_AND_LOG"
  build_android --emit-cdylib "$TMP_DIR/repaired.so"
  build_android --emit-cdylib "$TMP_DIR/reused.so"
  # One compile per runtime member (pion_rt.o + pion_io.o + pion_math.o + pion_budget_stub.o).
  [ "$(grep -c '^COMPILE .*/pion_rt\.o$' "$FAKE_AND_LOG")" = 1 ] || { cat "$FAKE_AND_LOG"; exit 1; }
  [ "$(grep -c '^COMPILE .*/pion_io\.o$' "$FAKE_AND_LOG")" = 1 ] || { cat "$FAKE_AND_LOG"; exit 1; }
  [ "$(grep -c '^COMPILE .*/pion_math\.o$' "$FAKE_AND_LOG")" = 1 ] || { cat "$FAKE_AND_LOG"; exit 1; }
  [ "$(grep -c '^COMPILE .*/pion_budget_stub\.o$' "$FAKE_AND_LOG")" = 1 ] || { cat "$FAKE_AND_LOG"; exit 1; }
  [ "$(grep -c '^COMPILE ' "$FAKE_AND_LOG")" = 4 ] || { cat "$FAKE_AND_LOG"; exit 1; }
  grep -aq 'pion_rt.o' "$1"
  grep -aq 'pion_io.o' "$1"
  grep -aq 'pion_math.o' "$1"
  grep -aq 'pion_budget_stub.o' "$1"

  # Replace the archiver at the same path. First publish with a working
  # tool, then prove a failing replacement cannot hit the previous key.
  export AR="$TMP_DIR/index-ar" PION_CACHE_DIR="$TMP_DIR/cas_cross_replaced"
  cat > "$AR" <<'SH'
#!/bin/sh
[ "$1" != --version ] || { echo PROBE >> "$FAKE_AND_LOG"; exit 1; }
status=00
[ "$status" = 00 ] || exit "$status"
exec "$FAKE_AND_DIR/llvm-ar" "$@"
SH
  export FAKE_AND_DIR
  : > "$FAKE_AND_LOG"
  build_android --emit-cdylib "$TMP_DIR/replaced.so"
  cp -p "$AR" "$AR.restored"
  mv "$AR.restored" "$AR"
  build_android --emit-cdylib "$TMP_DIR/restored.so"
  if [ "$(grep -c '^COMPILE ' "$FAKE_AND_LOG")" != 4 ] || grep -q '^PROBE' "$FAKE_AND_LOG"; then
    echo "FAIL: restored script recompiled the runtime or ran --version"; cat "$FAKE_AND_LOG"; exit 1
  fi
  # Same path, size and mtime, different contents.
  : > "$FAKE_AND_LOG"
  sed 's/^status=00$/status=42/' "$AR" > "$AR.changed"
  chmod +x "$AR.changed"
  touch -r "$AR" "$AR.changed"
  mv "$AR.changed" "$AR"
  if build_android --emit-cdylib "$TMP_DIR/bad.so" 2>"$TMP_DIR/ar.err"; then
    echo "FAIL: ignored AR failure"; exit 1
  fi
  grep -q 'E_CROSS_RUNTIME_BUILD.*index-ar.*42.*android_x64.*AR=' "$TMP_DIR/ar.err" || { cat "$TMP_DIR/ar.err"; exit 1; }

  if grep -q '^LINK ' "$FAKE_AND_LOG"; then echo "FAIL: linked after AR failure"; exit 1; fi
)
echo "[PASS] index-only static library / runtime rejected, cross runtime repaired and reused"

# 7c. Explicit matching android_x64 PION_RT_LIB must be reused directly without compiling pion_rt.c
CROSS_RT_A="$(ls "$TMP_DIR/cas_cross_rt/obj"/pion_rt_android_x64_*.a | head -n 1)"
[ -s "$CROSS_RT_A" ]
: > "$FAKE_AND_LOG"
FAKE_AND_LOG="$FAKE_AND_LOG" PION_ANDROID_CC="$FAKE_AND_CC" PION_RT_LIB="$CROSS_RT_A" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cross_rt2" \
  "$PIONC" build --release --target android_x64 --emit-cdylib "$TMP_DIR/cross_rt2.so" "$TMP_DIR/kernel.pion"
if grep -q '^COMPILE ' "$FAKE_AND_LOG"; then
  echo "FAIL: matching android_x64 PION_RT_LIB should not recompile pion_rt.c" >&2
  cat "$FAKE_AND_LOG" >&2
  exit 1
fi
grep -q "$CROSS_RT_A" "$FAKE_AND_LOG" || {
  echo "FAIL: matching android_x64 PION_RT_LIB was not passed to linker" >&2
  cat "$FAKE_AND_LOG" >&2
  exit 1
}

# 7c-neg. Negative ABI/arch check: the android_x64 archive (__errno) must be rejected for a
#         non-android_x64 ELF target (amd64_sysv on non-x86_64 Linux/macOS, arm64 on Linux x86_64),
#         proving 7c genuinely recognized elf_x86_64_android rather than failing open on "".
NEG_TARGET="amd64_sysv"
if [ "$UNAME_S" = "Linux" ] && [ "$UNAME_M" = "x86_64" ]; then
  NEG_TARGET="arm64"
fi
: > "$FAKE_AND_LOG"
if FAKE_FAIL_COMPILE=1 FAKE_AND_LOG="$FAKE_AND_LOG" CC="$FAKE_AND_CC" PION_RT_LIB="$CROSS_RT_A" \
    PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cross_rt_neg" \
    "$PIONC" build --release --target "$NEG_TARGET" --emit-cdylib "$TMP_DIR/cross_rt_neg.so" "$TMP_DIR/kernel.pion" \
    >"$TMP_DIR/cross_rt_neg.out" 2>"$TMP_DIR/cross_rt_neg.err"; then
  echo "FAIL: android_x64 PION_RT_LIB must not match $NEG_TARGET" >&2
  exit 1
fi
grep -q "elf_x86_64_android, not $NEG_TARGET" "$TMP_DIR/cross_rt_neg.err" || {
  echo "FAIL: expected 'elf_x86_64_android, not $NEG_TARGET', got:" >&2
  cat "$TMP_DIR/cross_rt_neg.err" >&2
  exit 1
}

# 7d. Mismatched host PION_RT_LIB when cross runtime cannot be built must fail with clear target mismatch error
: > "$FAKE_AND_LOG"
if FAKE_FAIL_COMPILE=1 FAKE_AND_LOG="$FAKE_AND_LOG" PION_ANDROID_CC="$FAKE_AND_CC" PION_RT_LIB="$RT_LIB" \
    PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cross_rt3" \
    "$PIONC" build --release --target android_x64 --emit-cdylib "$TMP_DIR/cross_rt3.so" "$TMP_DIR/kernel.pion" \
    >"$TMP_DIR/cross_rt3.out" 2>"$TMP_DIR/cross_rt3.err"; then
  echo "FAIL: mismatched host PION_RT_LIB with failing cross-rt build must not succeed" >&2
  exit 1
fi
grep -q 'not android_x64' "$TMP_DIR/cross_rt3.err" || {
  echo "FAIL: expected target mismatch diagnostic ('not android_x64'), got:" >&2
  cat "$TMP_DIR/cross_rt3.err" >&2
  exit 1
}
if grep -q '^LINK ' "$FAKE_AND_LOG"; then
  echo "FAIL: linker must not be invoked with mismatched host PION_RT_LIB" >&2
  exit 1
fi

# 7e. Cross-target multi-file executable link & single-file executable binary CAS hit:
#     both must pass the auto-built cross runtime (never "" or host PION_RT_LIB) to the linker,
#     and a repeat single-file cross build must hit the binary cache with zero relink.
cat > "$TMP_DIR/cross_multi_a.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, cross_helper(20).to_string())
  0
}
EOF
cat > "$TMP_DIR/cross_multi_b.pion" <<'EOF'
pub fn cross_helper(x : Int) -> Int { x * 2 + 2 }
EOF
: > "$FAKE_AND_LOG"
FAKE_AND_LOG="$FAKE_AND_LOG" PION_ANDROID_CC="$FAKE_AND_CC" PION_RT_LIB="$RT_LIB" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cross_multi" \
  "$PIONC" build --release --target android_x64 -o "$TMP_DIR/cross_multi_bin" \
    "$TMP_DIR/cross_multi_a.pion" "$TMP_DIR/cross_multi_b.pion"
MULTI_LINK="$(grep '^LINK ' "$FAKE_AND_LOG" | head -n 1)"
case "$MULTI_LINK" in
  *"$RT_LIB"*)
    echo "FAIL: host PION_RT_LIB leaked into multi-file android_x64 exe link: $MULTI_LINK" >&2
    exit 1 ;;
  *pion_rt_android_x64_*) ;;
  *)
    echo "FAIL: expected pion_rt_android_x64_*.a in multi-file exe link: $MULTI_LINK" >&2
    exit 1 ;;
esac
# Repeat single-file cross exe build in the same CAS must hit bin cache (0 COMPILE, 0 LINK)
: > "$FAKE_AND_LOG"
FAKE_AND_LOG="$FAKE_AND_LOG" PION_ANDROID_CC="$FAKE_AND_CC" PION_RT_LIB="$RT_LIB" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cross_single_hit" \
  "$PIONC" build --release --target android_x64 -o "$TMP_DIR/cross_single_bin1" "$TMP_DIR/kernel.pion"
grep -q '^LINK .*pion_rt_android_x64_' "$FAKE_AND_LOG" || {
  echo "FAIL: cold single-file cross exe link missing pion_rt_android_x64_*.a" >&2
  cat "$FAKE_AND_LOG" >&2
  exit 1
}
: > "$FAKE_AND_LOG"
FAKE_AND_LOG="$FAKE_AND_LOG" PION_ANDROID_CC="$FAKE_AND_CC" PION_RT_LIB="$RT_LIB" \
  PION_SRC="$ROOT_DIR" PION_CACHE_DIR="$TMP_DIR/cas_cross_single_hit" \
  "$PIONC" build --release --target android_x64 -o "$TMP_DIR/cross_single_bin2" "$TMP_DIR/kernel.pion"
if grep -qE '^(COMPILE|LINK) ' "$FAKE_AND_LOG"; then
  echo "FAIL: warm single-file cross exe build missed binary cache:" >&2
  cat "$FAKE_AND_LOG" >&2
  exit 1
fi
[ -s "$TMP_DIR/cross_single_bin2" ]
echo "  [cross PION_RT_LIB OK] zero-CC staticlib/obj/--no-main, auto cross-rt fallback on host PION_RT_LIB, matching PION_RT_LIB reuse, multi-file exe link, warm bin CAS hit, and clear mismatch error"

fi
}

apple_sdk_if_host() {
  if [ "$HOST_CHECKS" = 1 ]; then
    apple_sdk_cases
  fi
}

e2e_pair apple_sdk_if_host cross_cases

echo "p29a_multi_target E2E: OK"
