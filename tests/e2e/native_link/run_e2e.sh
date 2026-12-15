#!/bin/sh
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

LIB_DIR="$TMP_DIR/native_lib"
APP_DIR="$TMP_DIR/native_app"
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$LIB_DIR/src" "$LIB_DIR/csrc" "$LIB_DIR/vendor" "$LIB_DIR/extlib" "$APP_DIR/src" "$CAS_DIR"

CC_BIN="${CC:-cc}"

# 1. Precompiled static library in sub-package linked via `objects`
cat > "$TMP_DIR/ext_obj.c" <<'EOF'
#include <stdint.h>
int64_t ext_obj_val(void) { return 100; }
EOF
"$CC_BIN" -O2 -c "$TMP_DIR/ext_obj.c" -o "$TMP_DIR/ext_obj.o"
ar rcs "$LIB_DIR/vendor/libextobj.a" "$TMP_DIR/ext_obj.o"

# 2. Precompiled static library in sub-package linked via `search_paths` (-L) + `libs` (-l)
cat > "$TMP_DIR/search_lib.c" <<'EOF'
#include <stdint.h>
int64_t search_lib_val(void) { return 77; }
EOF
"$CC_BIN" -O2 -c "$TMP_DIR/search_lib.c" -o "$TMP_DIR/search_lib.o"
ar rcs "$LIB_DIR/extlib/libsearchdemo.a" "$TMP_DIR/search_lib.o"

# 3. Local C header + C stub in sub-package (also verifies `#include "pion_rt.h"` works)
cat > "$LIB_DIR/csrc/c_helper.h" <<'EOF'
#ifndef C_HELPER_H
#define C_HELPER_H
#define C_HELPER_MAGIC 40
#endif
EOF

cat > "$LIB_DIR/csrc/c_helper.c" <<'EOF'
#include <stdint.h>
#include "pion_rt.h"
#include "c_helper.h"

int64_t c_helper_val(void) {
    void *s = pion_str_from_cstr("hi", 2);
    int64_t n = pion_str_len(s);
    pion_rc_dec(s);
    return (int64_t)C_HELPER_MAGIC + n;
}
EOF

# 4. C++ stub in sub-package using std::string + extern "C" + #include "pion_rt.h"
cat > "$LIB_DIR/csrc/cxx_shim.cc" <<'EOF'
#include <cstdint>
#include <string>
#include "pion_rt.h"

extern "C" int64_t cxx_str_len(int64_t extra) {
    std::string s = "hello_cxx";
    void *ps = pion_str_from_cstr(s.c_str(), static_cast<int64_t>(s.size()));
    int64_t n = pion_str_len(ps);
    pion_rc_dec(ps);
    return n + extra;
}
EOF

# 5. Platform-specific C stubs in sub-package:
#    - macOS: calls CoreFoundation's CFAbsoluteTimeGetCurrent()
#    - Linux: exercises [link.linux] libs = ["stdc++"]
cat > "$LIB_DIR/csrc/plat_macos.c" <<'EOF'
#include <stdint.h>
extern double CFAbsoluteTimeGetCurrent(void);
int64_t plat_check(void) {
    double t = CFAbsoluteTimeGetCurrent();
    return t > 0.0 ? 1 : 0;
}
EOF

cat > "$LIB_DIR/csrc/plat_linux.c" <<'EOF'
#include <stdint.h>
int64_t plat_check(void) {
    return 1;
}
EOF

# 6. Sub-package pion.toml declaring all native link settings (relative to native_lib)
cat > "$LIB_DIR/pion.toml" <<'EOF'
[package]
name = "native_lib"
version = "0.1.0"

[link]
libs = [
  "searchdemo",
]
search_paths = ["extlib"]
objects = ["vendor/libextobj.a"]
c_sources = [
  "csrc/c_helper.c",
  # C++ stub
  "csrc/cxx_shim.cc",
]
cc_flags = ["-O2", "-Icsrc"]

[link.macos]
frameworks = [
  "CoreFoundation",
]
rpaths = [
  "@executable_path/../lib",
  "extlib",
]
c_sources = ["csrc/plat_macos.c"]

[link.linux]
libs = ["stdc++"]
rpaths = [
  "$ORIGIN/../lib",
  "extlib",
]
c_sources = ["csrc/plat_linux.c"]
EOF

cat > "$LIB_DIR/src/lib.pion" <<'EOF'
extern "C" fn c_helper_val() -> Int64 = "c_helper_val"

extern "C" fn cxx_str_len(extra : Int64) -> Int64 = "cxx_str_len"

extern "C" fn ext_obj_val() -> Int64 = "ext_obj_val"

extern "C" fn search_lib_val() -> Int64 = "search_lib_val"

extern "C" fn plat_check() -> Int64 = "plat_check"

pub fn get_c_val() -> Int64 {
  c_helper_val()
}

pub fn get_cxx_val(extra : Int64) -> Int64 {
  cxx_str_len(extra)
}

pub fn get_obj_val() -> Int64 {
  ext_obj_val()
}

pub fn get_search_val() -> Int64 {
  search_lib_val()
}

pub fn get_plat_val() -> Int64 {
  plat_check()
}

pub fn summary() -> String {
  "native_link ok: c=" +
  c_helper_val().to_string() +
  " cxx=" +
  cxx_str_len(2L).to_string() +
  " obj=" +
  ext_obj_val().to_string() +
  " search=" +
  search_lib_val().to_string() +
  " plat=" +
  plat_check().to_string()
}
EOF

cat > "$LIB_DIR/lib_test.pion" <<'EOF'
test "subpkg native link c/cxx/static/platform" {
  debug_assert(get_c_val() > 0L, "c_helper_val")
  debug_assert(get_cxx_val(2L) == 11L, "cxx_str_len")
  debug_assert(get_obj_val() >= 100L, "ext_obj_val")
  debug_assert(get_search_val() == 77L, "search_lib_val")
  debug_assert(get_plat_val() == 1L, "plat_check")
}
EOF

# 7. Root package importing native_lib with NO [link] section of its own
cat > "$APP_DIR/pion.toml" <<'EOF'
[package]
name = "native_app"
version = "0.1.0"

[dependencies]
native_lib = { path = "../native_lib" }
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "native_lib"

pub fn main(world : World) -> Int {
  io_println(world, native_lib::summary())
  0
}
EOF

cat > "$APP_DIR/main_test.pion" <<'EOF'
test "root app links transitive subpkg native deps" {
  debug_assert(native_lib::get_c_val() > 0L, "root c_helper_val")
  debug_assert(native_lib::get_cxx_val(2L) == 11L, "root cxx_str_len")
  debug_assert(native_lib::get_obj_val() >= 100L, "root ext_obj_val")
  debug_assert(native_lib::get_search_val() == 77L, "root search_lib_val")
  debug_assert(native_lib::get_plat_val() == 1L, "root plat_check")
}
EOF

# Snapshot both package directories to prove zero pollution
BEFORE=$(find "$LIB_DIR" "$APP_DIR" -type f | sort)

# Cold run: sub-package c_sources compiled (MISS) and linked into root app
OUT1=$(PION_CACHE_DIR="$CAS_DIR" PION_CAS_TRACE=1 "$PIONC" run "$APP_DIR" 2>"$TMP_DIR/trace1.log")
echo "native_link cold -> $OUT1"
if [ "$OUT1" != "native_link ok: c=42 cxx=11 obj=100 search=77 plat=1" ]; then
  echo "FAIL: native_link cold output mismatch: $OUT1" >&2
  cat "$TMP_DIR/trace1.log" >&2
  exit 1
fi
grep -q '\[cas\] cstub=.*c_helper\.c MISS' "$TMP_DIR/trace1.log"
grep -q '\[cas\] cstub=.*cxx_shim\.cc MISS' "$TMP_DIR/trace1.log"

AFTER=$(find "$LIB_DIR" "$APP_DIR" -type f | sort)
if [ "$BEFORE" != "$AFTER" ]; then
  echo "FAIL: native_link polluted workspace directories!" >&2
  exit 1
fi

# Warm run: c_sources cache HIT
OUT2=$(PION_CACHE_DIR="$CAS_DIR" PION_CAS_TRACE=1 "$PIONC" run "$APP_DIR" 2>"$TMP_DIR/trace2.log")
echo "native_link warm -> $OUT2"
if [ "$OUT2" != "$OUT1" ]; then
  echo "FAIL: native_link warm output mismatch: $OUT2" >&2
  exit 1
fi
grep -q '\[cas\] cstub=.*c_helper\.c HIT' "$TMP_DIR/trace2.log"
grep -q '\[cas\] cstub=.*cxx_shim\.cc HIT' "$TMP_DIR/trace2.log"
if grep -q '\[cas\] cstub=.*MISS' "$TMP_DIR/trace2.log"; then
  echo "FAIL: expected 100% cstub cache HIT on warm run" >&2
  cat "$TMP_DIR/trace2.log" >&2
  exit 1
fi

# pionc test --deps --json on multi-package graph (both native_lib and native_app tests must pass)
TEST_OUT=$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --deps --json "$APP_DIR")
echo "native_link test -> $TEST_OUT"
printf '%s' "$TEST_OUT" | grep -q '"ok":true'
printf '%s' "$TEST_OUT" | grep -q '"total":2'
printf '%s' "$TEST_OUT" | grep -q '"passed":2'
printf '%s' "$TEST_OUT" | grep -q '"failed":0'
printf '%s' "$TEST_OUT" | grep -q '"packages":\["native_lib","native_app"\]'

# Header modification in sub-package invalidates cstub CAS key (changes size for 1s-mtime FS determinism)
cat > "$LIB_DIR/csrc/c_helper.h" <<'EOF'
#ifndef C_HELPER_H
#define C_HELPER_H
#define C_HELPER_MAGIC 50 /* updated */
#endif
EOF
OUT3=$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" run "$APP_DIR")
echo "native_link header-updated -> $OUT3"
if [ "$OUT3" != "native_link ok: c=52 cxx=11 obj=100 search=77 plat=1" ]; then
  echo "FAIL: header edit did not invalidate cstub cache: $OUT3" >&2
  exit 1
fi

# External static library (.a) modification in sub-package invalidates root app binary cache key
cat > "$TMP_DIR/ext_obj.c" <<'EOF'
#include <stdint.h>
int64_t ext_obj_val(void) { return 200; }
int64_t ext_obj_extra_pad(void) { return 1; }
EOF
"$CC_BIN" -O2 -c "$TMP_DIR/ext_obj.c" -o "$TMP_DIR/ext_obj.o"
rm -f "$LIB_DIR/vendor/libextobj.a"
ar rcs "$LIB_DIR/vendor/libextobj.a" "$TMP_DIR/ext_obj.o"
OUT4=$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" run "$APP_DIR")
echo "native_link objects-updated -> $OUT4"
if [ "$OUT4" != "native_link ok: c=52 cxx=11 obj=200 search=77 plat=1" ]; then
  echo "FAIL: objects (.a) update did not invalidate binary cache: $OUT4" >&2
  exit 1
fi

# libm only as needed (Linux ELF): the runtime's libm wrappers are their own
# member pion_math.o of libpionrt.a and pionc links
# `-Wl,--as-needed -lm -Wl,--no-as-needed`, so a program (or a
# cdylib) that reaches no libm function records no `DT_NEEDED libm.so.6`, while
# one that does (the runtime's `math_*` builtins, or a direct libm call such as
# `Double::pow`) links and runs with it.
if [ "$(uname -s)" = "Linux" ] && command -v readelf >/dev/null 2>&1; then
  LM_DIR="$TMP_DIR/libm"
  mkdir -p "$LM_DIR"
  printf 'pub fn main(world : World) -> Int {\n  io_println(world, "no libm")\n  0\n}\n' > "$LM_DIR/nomath.pion"
  cat > "$LM_DIR/math.pion" <<'PION'
pub fn main(world : World) -> Int {
  let a = math_floor(math_sin(1.0) * 1000000.0)
  let b = math_ceil(math_cos(1.0) * 1000000.0)
  let c = math_pow(2.0, 10.0) + math_sqrt(1764.0)
  let two : Double = 2.0
  let d = two.pow(0.5)
  io_println(world, a.to_string() + " " + b.to_string() + " " + c.to_string() + " " + math_floor(d * 1000.0).to_string())
  0
}
PION
  printf 'pub extern "C" fn lm_add(a : Int, b : Int) -> Int {\n  a + b\n}\n' > "$LM_DIR/lib.pion"
  needs_libm() {
    readelf -d "$1" | grep 'NEEDED' | grep -q 'libm\.so'
  }
  for LM_MODE in "" "--release"; do
    # shellcheck disable=SC2086
    PION_CACHE_DIR="$CAS_DIR" "$PIONC" build $LM_MODE -o "$LM_DIR/nomath" "$LM_DIR/nomath.pion"
    [ "$("$LM_DIR/nomath")" = "no libm" ] || { echo "FAIL: libm-free program output" >&2; exit 1; }
    if needs_libm "$LM_DIR/nomath"; then
      echo "FAIL: program without libm calls records DT_NEEDED libm (${LM_MODE:-dev}):" >&2
      readelf -d "$LM_DIR/nomath" | grep NEEDED >&2
      exit 1
    fi
    # shellcheck disable=SC2086
    PION_CACHE_DIR="$CAS_DIR" "$PIONC" build $LM_MODE -o "$LM_DIR/math" "$LM_DIR/math.pion"
    LM_OUT="$("$LM_DIR/math")"
    if [ "$LM_OUT" != "841470 540303 1066 1414" ]; then
      echo "FAIL: libm program output (${LM_MODE:-dev}): $LM_OUT" >&2
      exit 1
    fi
    # A dynamic glibc program names libm.so.6; a static or musl one has none to name.
    if readelf -d "$LM_DIR/math" | grep 'NEEDED' | grep -q 'libc\.so\.6' && ! needs_libm "$LM_DIR/math"; then
      echo "FAIL: program calling libm lacks DT_NEEDED libm (${LM_MODE:-dev})" >&2
      exit 1
    fi
  done
  PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --no-main --emit-cdylib "$LM_DIR/liblm.so" "$LM_DIR/lib.pion"
  if needs_libm "$LM_DIR/liblm.so"; then
    echo "FAIL: cdylib without libm calls records DT_NEEDED libm:" >&2
    readelf -d "$LM_DIR/liblm.so" | grep NEEDED >&2
    exit 1
  fi
  # Only a package's C inputs call the runtime's libm wrapper (pion_math.o):
  # `objects` and `libs` come after libpionrt.a on the link line, so a
  # single-pass archive linker (GNU ld.bfd: PION_NO_FAST_LD=1 keeps the system
  # default) needs pionc's rescan of the runtime archive. Both linkers, exe and
  # cdylib (whose wrapper must be defined, not left to the loader).
  cat > "$LM_DIR/ext.c" <<'C'
#include <stdint.h>
double pion_math_sin(double x);
int64_t lm_ext_sin(void) { return (int64_t)(pion_math_sin(1.0) * 1000000.0); }
C
  "$CC_BIN" -O2 -fPIC -c "$LM_DIR/ext.c" -o "$LM_DIR/ext.o"
  # `asneeded`: `flags` leave `--as-needed` on, so pionc adds a plain `-lm`
  # (the state it would otherwise set and restore by hand).
  for LM_KIND in objects libs asneeded; do
    LM_PKG="$LM_DIR/pkg_$LM_KIND"
    mkdir -p "$LM_PKG/src" "$LM_PKG/vendor"
    if [ "$LM_KIND" = objects ]; then
      cp "$LM_DIR/ext.o" "$LM_PKG/vendor/ext.o"
      LM_LINK='objects = ["vendor/ext.o"]'
    elif [ "$LM_KIND" = asneeded ]; then
      cp "$LM_DIR/ext.o" "$LM_PKG/vendor/ext.o"
      LM_LINK='objects = ["vendor/ext.o"]
flags = ["-Wl,--as-needed"]'
    else
      rm -f "$LM_PKG/vendor/liblmext.a"
      ar rcs "$LM_PKG/vendor/liblmext.a" "$LM_DIR/ext.o"
      LM_LINK='libs = ["lmext"]
search_paths = ["vendor"]'
    fi
    printf '[package]\nname = "lm_%s"\nversion = "0.1.0"\n\n[link]\n%s\n' "$LM_KIND" "$LM_LINK" > "$LM_PKG/pion.toml"
    printf 'extern "C" fn lm_ext_sin() -> Int64 = "lm_ext_sin"\n\npub fn main(world : World) -> Int {\n  io_println(world, lm_ext_sin().to_string())\n  0\n}\n\npub extern "C" fn lm_ext_call() -> Int64 {\n  lm_ext_sin()\n}\n' > "$LM_PKG/src/main.pion"
    for LM_LD in system auto; do
      if [ "$LM_LD" = system ]; then LM_NOFAST=1; else LM_NOFAST=0; fi
      PION_NO_FAST_LD=$LM_NOFAST PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release -o "$LM_PKG/app" "$LM_PKG" || {
        echo "FAIL: [link] $LM_KIND calling pion_math_sin did not link ($LM_LD linker)" >&2
        exit 1
      }
      [ "$("$LM_PKG/app")" = "841470" ] || { echo "FAIL: [link] $LM_KIND libm program output ($LM_LD linker)" >&2; exit 1; }
      PION_NO_FAST_LD=$LM_NOFAST PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --no-main --emit-cdylib "$LM_PKG/liblmext.so" "$LM_PKG" || {
        echo "FAIL: [link] $LM_KIND cdylib calling pion_math_sin did not link ($LM_LD linker)" >&2
        exit 1
      }
      if nm -D --undefined-only "$LM_PKG/liblmext.so" | grep -q 'pion_math_sin'; then
        echo "FAIL: [link] $LM_KIND cdylib left pion_math_sin undefined ($LM_LD linker)" >&2
        exit 1
      fi
    done
  done
  # The rescan goes by the runtime file's archive magic, not its name: a
  # PION_RT_LIB archive without the `.a` suffix is repeated too.
  LM_RT_LIB="${PION_RT_LIB:-}"
  [ -n "$LM_RT_LIB" ] && [ -f "$LM_RT_LIB" ] || LM_RT_LIB="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)/out/libpionrt.a"
  if [ -f "$LM_RT_LIB" ]; then
    cp "$LM_RT_LIB" "$LM_DIR/rt_ar"
    PION_RT_LIB="$LM_DIR/rt_ar" PION_NO_FAST_LD=1 PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release -o "$LM_DIR/pkg_objects/app_noext" "$LM_DIR/pkg_objects" || {
      echo "FAIL: suffix-less PION_RT_LIB archive was not rescanned for pion_math_sin" >&2
      exit 1
    }
    [ "$("$LM_DIR/pkg_objects/app_noext")" = "841470" ] || { echo "FAIL: suffix-less PION_RT_LIB program output" >&2; exit 1; }
  fi
  echo "native_link libm as needed: OK"
fi


echo "native_link multi-pkg workspace E2E: OK"
