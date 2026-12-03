#!/bin/sh
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
CC_BIN="${CC:-cc}"
RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
UNAME_S=$(uname -s)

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

echo "=== P29-A/B [1/4] --emit-asm across all 11 native targets ==="
check_asm_target arm64_apple   '(^|[[:space:]])ret($|[[:space:]])'
check_asm_target amd64_apple   '(^|[[:space:]])(ret|retq)($|[[:space:]])'
check_asm_target amd64_sysv    '(^|[[:space:]])(ret|retq)($|[[:space:]])'
check_asm_target amd64_win     '(^|[[:space:]])(ret|retq)($|[[:space:]])'
check_asm_target arm64_win     '(^|[[:space:]])ret($|[[:space:]])'
check_asm_target arm64         '(^|[[:space:]])ret($|[[:space:]])'
check_asm_target rv64          '(^|[[:space:]])(sd|ret)($|[[:space:]])'
check_asm_target ios_arm64     '(^|[[:space:]])ret($|[[:space:]])'
check_asm_target ios_sim_arm64 '(^|[[:space:]])ret($|[[:space:]])'
check_asm_target android_arm64 '(^|[[:space:]])ret($|[[:space:]])'
check_asm_target android_x64   '(^|[[:space:]])(ret|retq)($|[[:space:]])'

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
  python3 - "$obj_path" "$exp_plat" "$exp_ver" <<'PYEOF'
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

env -u PION_IOS_DEPLOYMENT_TARGET -u IPHONEOS_DEPLOYMENT_TARGET \
  CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target ios_arm64 --emit-obj "$IOS_O_16" "$TMP_DIR/kernel.pion"
check_ios_macho "$IOS_O_16" 2 16.0

env -u IPHONEOS_DEPLOYMENT_TARGET \
  PION_IOS_DEPLOYMENT_TARGET=17.4 \
  CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target ios_arm64 --emit-obj "$IOS_O_174" "$TMP_DIR/kernel.pion"
check_ios_macho "$IOS_O_174" 2 17.4

env -u PION_IOS_DEPLOYMENT_TARGET -u IPHONEOS_DEPLOYMENT_TARGET \
  CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target ios_sim_arm64 --emit-obj "$IOSSIM_O_16" "$TMP_DIR/kernel.pion"
check_ios_macho "$IOSSIM_O_16" 7 16.0

env -u PION_IOS_DEPLOYMENT_TARGET \
  IPHONEOS_DEPLOYMENT_TARGET=18.2.1 \
  CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target ios_sim_arm64 --emit-obj "$IOSSIM_O_1821" "$TMP_DIR/kernel.pion"
check_ios_macho "$IOSSIM_O_1821" 7 18.2.1

# Malformed iOS deployment target MUST fail fast instead of silently writing 16.0.
if env -u IPHONEOS_DEPLOYMENT_TARGET PION_IOS_DEPLOYMENT_TARGET=garbage \
  CC=/nonexistent-cc-must-not-run PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$CAS_DIR" \
  "$PIONC" build --target ios_arm64 --emit-obj "$TMP_DIR/kernel_bad.o" "$TMP_DIR/kernel.pion" 2>/dev/null; then
  echo "FAIL: malformed PION_IOS_DEPLOYMENT_TARGET=garbage unexpectedly succeeded" >&2
  exit 1
fi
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
else
  echo "  NOTE: non-macOS host ($UNAME_S); skipping Apple amd64_apple / Xcode SDK link checks"
fi

echo "p29a_multi_target E2E: OK"
