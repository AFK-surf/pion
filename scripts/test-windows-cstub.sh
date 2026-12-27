#!/bin/sh
# Run both MinGW cstub suites in one Wave 2 worker, with separate cold caches.
set -eu
PIONC=$1
TMP_DIR=$2
# Count without spawning find, wc and tr on each cold/warm assertion.
count_cstub_objects() {
  set -- "$1"/obj/cstub_*.o
  if [ -f "$1" ]; then echo "$#"; else echo 0; fi
}

# Lightweight Windows cstub CAS (cold -> warm HIT with 0 obj/ bloat -> header edit MISS) + extern "C" fn value smoke
WIN_CSTUB_WS="$TMP_DIR/win_cstub_ws"
WIN_CSTUB_CAS="$TMP_DIR/cas_win_cstub"
mkdir -p "$WIN_CSTUB_WS/pkg/src" "$WIN_CSTUB_WS/pkg/csrc" "$WIN_CSTUB_CAS"
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/csrc/win_hdr.h"
#define WIN_CSTUB_BASE 100
EOF
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/csrc/win_stub.c"
#include <stdint.h>
#include "win_hdr.h"
static int32_t g_win_acc = 0;
int32_t win_cstub_base(void) { return WIN_CSTUB_BASE; }
int32_t win_add_i32(int32_t a, int32_t b) { return a + b; }
void win_bump_void(int32_t d) { g_win_acc += d; }
int32_t win_get_acc(void) { return g_win_acc; }
double win_half_f64(double x) { return x * 0.5; }
EOF
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/pion.toml"
[package]
name = "win_cstub_pkg"
version = "0.1.0"

[link]
c_sources = ["csrc/win_stub.c"]
EOF
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/src/main.pion"
extern "C" fn win_cstub_base() -> Int = "win_cstub_base"
extern "C" fn win_add_i32(a : Int, b : Int) -> Int = "win_add_i32"
extern "C" fn win_bump_void(d : Int) -> Unit = "win_bump_void"
extern "C" fn win_get_acc() -> Int = "win_get_acc"
extern "C" fn win_half_f64(x : Double) -> Double = "win_half_f64"

fn apply2(f : (Int, Int) -> Int, a : Int, b : Int) -> Int { f(a, b) }
fn apply_v(f : (Int) -> Unit, d : Int) -> Unit { f(d) }

pub fn main(w : World) -> Int {
  let f_add : (Int, Int) -> Int = win_add_i32
  let f_half : (Double) -> Double = win_half_f64
  apply_v(win_bump_void, 7)
  let sum = apply2(f_add, win_cstub_base(), win_get_acc())
  let h = f_half(10.0)
  io_println(w, "win_cstub=" + sum.to_string() + ",half=" + h.to_int().to_string())
  0
}
#![allow_unsafe]
EOF
PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_CAS" "$PIONC" build -o "$TMP_DIR/win_cstub_1.exe" "$WIN_CSTUB_WS/pkg" 2>"$TMP_DIR/win_cstub_1.trace"
WIN_CSTUB_OUT1="$("$TMP_DIR/win_cstub_1.exe" | tr -d '\r')"
[ "$WIN_CSTUB_OUT1" = "win_cstub=107,half=5" ] || { echo "FAIL: Windows cstub cold output mismatch: '$WIN_CSTUB_OUT1'" >&2; exit 1; }
if grep -q "(local:" "$TMP_DIR/win_cstub_1.trace"; then
  echo "FAIL: Windows cstub cold build fell back to local:" >&2
  cat "$TMP_DIR/win_cstub_1.trace" >&2
  exit 1
fi
WIN_CSTUB_OBJS_1="$(count_cstub_objects "$WIN_CSTUB_CAS")"
[ "$WIN_CSTUB_OBJS_1" = "1" ] || { echo "FAIL: Windows cstub cold expected 1 cstub_*.o, got $WIN_CSTUB_OBJS_1" >&2; exit 1; }

PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_CAS" "$PIONC" build -o "$TMP_DIR/win_cstub_2.exe" "$WIN_CSTUB_WS/pkg" 2>"$TMP_DIR/win_cstub_2.trace"
grep -q "cstub=.*win_stub\.c HIT key=" "$TMP_DIR/win_cstub_2.trace" || { echo "FAIL: Windows cstub warm build did not HIT:" >&2; cat "$TMP_DIR/win_cstub_2.trace" >&2; exit 1; }
WIN_CSTUB_OBJS_2="$(count_cstub_objects "$WIN_CSTUB_CAS")"
[ "$WIN_CSTUB_OBJS_2" = "1" ] || { echo "FAIL: Windows cstub warm build bloated obj/ ($WIN_CSTUB_OBJS_1 -> $WIN_CSTUB_OBJS_2)" >&2; exit 1; }

cat <<'EOF' > "$WIN_CSTUB_WS/pkg/csrc/win_hdr.h"
#define WIN_CSTUB_BASE 200
EOF
PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_CAS" "$PIONC" build -o "$TMP_DIR/win_cstub_3.exe" "$WIN_CSTUB_WS/pkg" 2>"$TMP_DIR/win_cstub_3.trace"
grep -q "cstub=.*win_stub\.c MISS key=" "$TMP_DIR/win_cstub_3.trace" || { echo "FAIL: Windows cstub header-edit build did not MISS:" >&2; cat "$TMP_DIR/win_cstub_3.trace" >&2; exit 1; }
WIN_CSTUB_OUT3="$("$TMP_DIR/win_cstub_3.exe" | tr -d '\r')"
[ "$WIN_CSTUB_OUT3" = "win_cstub=207,half=5" ] || { echo "FAIL: Windows cstub header-edit output mismatch: '$WIN_CSTUB_OUT3'" >&2; exit 1; }

# `test --no-run` shares the objects of `build` and sees a header that
# `__has_include` missed before.
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/csrc/win_probe.c"
#include <stdint.h>
#include <stdio.h>
#if __has_include("win_made.h")
#include "win_made.h"
#else
#define WIN_MADE 1
#endif
int32_t win_probe(void) { return WIN_MADE; }
EOF
sed -i 's|"csrc/win_stub.c"|"csrc/win_stub.c", "csrc/win_probe.c"|' "$WIN_CSTUB_WS/pkg/pion.toml"
cat <<'EOF' > "$WIN_CSTUB_WS/pkg/src/probe_test.pion"
extern "C" fn win_probe() -> Int = "win_probe"
test "win_probe" (w : World) { io_println(w, "win_probe=" + unsafe { win_probe() }.to_string()) }
EOF
win_norun() { # <case> <"misses hits"> <probe> <pionc args...>
  _case=$1; _want=$2; _probe=$3
  shift 3
  PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_CAS" "$PIONC" test "$@" "$WIN_CSTUB_WS/pkg" >"$TMP_DIR/win_norun.out" 2>"$TMP_DIR/win_norun.trace" || {
    cat "$TMP_DIR/win_norun.out" "$TMP_DIR/win_norun.trace" >&2
    exit 1
  }
  _got="$(grep -c 'cstub=.* MISS' "$TMP_DIR/win_norun.trace" || true) $(grep -c 'cstub=.* HIT' "$TMP_DIR/win_norun.trace" || true)"
  if [ "$_got" != "$_want" ] || { [ "$_probe" != - ] && ! grep -q "win_probe=$_probe" "$TMP_DIR/win_norun.out"; }; then
    echo "FAIL: WIN_NORUN_CSTUB gcc: $_case: C objects compiled and reused: $_got, want $_want, win_probe=$_probe" >&2
    cat "$TMP_DIR/win_norun.out" "$TMP_DIR/win_norun.trace" >&2
    exit 1
  fi
  echo "[PASS] WIN_NORUN_CSTUB gcc: $_case: compiled and reused: $_got"
}
win_norun "first --no-run after build" "1 1" - --no-run --json
win_norun "second --no-run" "0 2" - --no-run --json
win_norun "test after --no-run" "0 2" 1
printf '#define WIN_MADE 2\n' > "$WIN_CSTUB_WS/pkg/csrc/win_made.h"
win_norun "header found by __has_include added" "1 1" 2
printf '#define WIN_MADE 3\n' > "$WIN_CSTUB_WS/pkg/csrc/win_made.h"
win_norun "header changed" "1 1" 3
echo "[PASS] Windows cstub CAS (cold -> warm HIT -> header edit MISS) + extern \"C\" fn value smoke"

# Multi-file parallel (--jobs 2) Windows cstub CAS E2E:
#   MSYS2 gcc/g++: par_lib (2 .c + 2 .cpp + par_hdr.h) + par_app (1 .c + test)
#   The MSVC variant runs separately in Wave 1.
WIN_CSTUB_PAR_WS="$TMP_DIR/win_cstub_par_ws"
WIN_CSTUB_PAR_CAS="$TMP_DIR/cas_win_cstub_par"
mkdir -p "$WIN_CSTUB_PAR_WS/par_lib/src" "$WIN_CSTUB_PAR_WS/par_lib/csrc" \
         "$WIN_CSTUB_PAR_WS/par_app/src" "$WIN_CSTUB_PAR_WS/par_app/csrc" \
         "$WIN_CSTUB_PAR_CAS"
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/par_hdr.h"
#define PAR_BASE 100
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/c1.c"
#include <stdint.h>
#include "par_hdr.h"
int32_t par_c1(void) { return PAR_BASE + 1; }
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/c2.c"
#include <pthread.h>
#include <stdint.h>
#include "par_hdr.h"
static _Thread_local int32_t own = 1;
static void *run(void *out) { own = 2; *(int32_t *)out = PAR_BASE + own; return NULL; }
int32_t par_c2(void) {
  pthread_t t;
  int32_t got = 0;
  if (pthread_create(&t, NULL, run, &got) != 0 || pthread_join(t, NULL) != 0) return -1;
  return own == 1 ? got : -1;
}
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/p1.cpp"
#include <cstdint>
#include "par_hdr.h"
extern "C" int32_t par_p1(void) { return PAR_BASE + 3; }
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/csrc/p2.cpp"
#include <cstdint>
#include "par_hdr.h"
struct Thrown { int32_t n; };
extern "C" int32_t par_p2(void) {
  try { throw Thrown{4}; } catch (const Thrown &t) { return PAR_BASE + t.n; }
}
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/pion.toml"
[package]
name = "par_lib"
version = "0.1.0"

[link]
c_sources = ["csrc/c1.c", "csrc/c2.c", "csrc/p1.cpp", "csrc/p2.cpp"]
libs = ["pthread"]
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_lib/src/lib.pion"
extern "C" fn par_c1() -> Int = "par_c1"
extern "C" fn par_c2() -> Int = "par_c2"
extern "C" fn par_p1() -> Int = "par_p1"
extern "C" fn par_p2() -> Int = "par_p2"

pub fn lib_sum() -> Int {
  unsafe { par_c1() + par_c2() + par_p1() + par_p2() }
}
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_app/csrc/app_c.c"
#include <stdint.h>
int32_t par_app_c(void) { return 12; }
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_app/pion.toml"
[package]
name = "par_app"
version = "0.1.0"

[dependencies]
par_lib = { path = "../par_lib" }

[link]
c_sources = ["csrc/app_c.c"]
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_app/src/main.pion"
import "par_lib"

extern "C" fn par_app_c() -> Int = "par_app_c"

pub fn par_total() -> Int {
  par_lib::lib_sum() + unsafe { par_app_c() }
}

pub fn main(w : World) -> Int {
  io_println(w, "par_cstub=" + par_total().to_string())
  0
}
EOF
cat <<'EOF' > "$WIN_CSTUB_PAR_WS/par_app/src/app_test.pion"
test "par_cstub_ok" {
  debug_assert(par_total() == 422, "par_cstub_ok")
}
EOF

PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_PAR_CAS" "$PIONC" build --jobs 2 -o "$TMP_DIR/win_cstub_par_1.exe" "$WIN_CSTUB_PAR_WS/par_app" 2>"$TMP_DIR/win_cstub_par_1.trace"
WIN_PAR_CS_OUT1="$("$TMP_DIR/win_cstub_par_1.exe" | tr -d '\r')"
[ "$WIN_PAR_CS_OUT1" = "par_cstub=422" ] || { echo "FAIL: WIN_CSTUB_PAR cold output mismatch: '$WIN_PAR_CS_OUT1'" >&2; cat "$TMP_DIR/win_cstub_par_1.trace" >&2; exit 1; }
if grep -q "(local:" "$TMP_DIR/win_cstub_par_1.trace"; then
  echo "FAIL: WIN_CSTUB_PAR cold build fell back to local:" >&2
  cat "$TMP_DIR/win_cstub_par_1.trace" >&2
  exit 1
fi
# Its thread and its C++ exception come with it: nobody has the DLLs of MinGW but who has MinGW.
"$PIONC" diag deps --allow-system "$TMP_DIR/win_cstub_par_1.exe" >"$TMP_DIR/win_cstub_par_deps.out" 2>&1 || {
  echo "FAIL: WIN_CSTUB_PAR program needs a DLL that is not the system's:" >&2
  cat "$TMP_DIR/win_cstub_par_deps.out" >&2
  exit 1
}
WIN_PAR_CS_OBJS_1="$(count_cstub_objects "$WIN_CSTUB_PAR_CAS")"
if [ "$WIN_PAR_CS_OBJS_1" != "5" ]; then
  echo "FAIL: WIN_CSTUB_PAR cold expected 5 cstub_*.o, got $WIN_PAR_CS_OBJS_1" >&2
  cat "$TMP_DIR/win_cstub_par_1.trace" >&2
  exit 1
fi

PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_PAR_CAS" "$PIONC" build --jobs 2 -o "$TMP_DIR/win_cstub_par_2.exe" "$WIN_CSTUB_PAR_WS/par_app" 2>"$TMP_DIR/win_cstub_par_2.trace"
WIN_PAR_CS_HITS_2="$(grep -c '\[cas\] cstub=.* HIT ' "$TMP_DIR/win_cstub_par_2.trace" || true)"
if [ "$WIN_PAR_CS_HITS_2" != "5" ] || grep -q '\[cas\] cstub=.* MISS ' "$TMP_DIR/win_cstub_par_2.trace" || grep -q "(local:" "$TMP_DIR/win_cstub_par_2.trace"; then
  echo "FAIL: WIN_CSTUB_PAR warm build expected 5 HIT and 0 MISS/local (got hits=$WIN_PAR_CS_HITS_2):" >&2
  cat "$TMP_DIR/win_cstub_par_2.trace" >&2
  exit 1
fi
WIN_PAR_CS_OBJS_2="$(count_cstub_objects "$WIN_CSTUB_PAR_CAS")"
if [ "$WIN_PAR_CS_OBJS_2" != "5" ]; then
  echo "FAIL: WIN_CSTUB_PAR warm build bloated obj/ ($WIN_PAR_CS_OBJS_1 -> $WIN_PAR_CS_OBJS_2)" >&2
  cat "$TMP_DIR/win_cstub_par_2.trace" >&2
  exit 1
fi

PION_CAS_TRACE=1 PION_CACHE_DIR="$WIN_CSTUB_PAR_CAS" "$PIONC" test --jobs 2 "$WIN_CSTUB_PAR_WS/par_app" > "$TMP_DIR/win_cstub_par_test.out" 2>"$TMP_DIR/win_cstub_par_test.trace"
WIN_PAR_CS_HITS_T="$(grep -c '\[cas\] cstub=.* HIT ' "$TMP_DIR/win_cstub_par_test.trace" || true)"
if [ "$WIN_PAR_CS_HITS_T" != "5" ] || grep -q '\[cas\] cstub=.* MISS ' "$TMP_DIR/win_cstub_par_test.trace" || grep -q "(local:" "$TMP_DIR/win_cstub_par_test.trace"; then
  echo "FAIL: WIN_CSTUB_PAR warm test expected 5 HIT and 0 MISS/local (got hits=$WIN_PAR_CS_HITS_T):" >&2
  cat "$TMP_DIR/win_cstub_par_test.trace" >&2
  exit 1
fi
echo "[PASS] Windows parallel cstub CAS (MSYS2 --jobs 2: 2 .c + 2 .cpp + app .c, cold -> warm build HIT -> warm test HIT)"
