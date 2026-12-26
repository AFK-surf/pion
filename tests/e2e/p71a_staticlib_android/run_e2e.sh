#!/usr/bin/env sh
set -eu
. "$(dirname -- "$0")/../lib.sh"

ROOT_DIR="$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc_linux}"
if [ ! -x "$PIONC" ] && [ -x "$ROOT_DIR/out/pionc2" ]; then
  PIONC="$ROOT_DIR/out/pionc2"
fi
RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
CC_BIN="${CC:-cc}"

FIX_DIR="$(mktemp -d)"
TMP_DIR="$FIX_DIR"
trap 'rm -rf "$FIX_DIR"' EXIT
export PION_CACHE_DIR="$FIX_DIR/cas"

echo "=== P71-A E2E: staticlib / extern C init / c_sources -O3 / AR / -shared / --entry-symbol / --no-main ==="

mkdir -p "$FIX_DIR/fixtures/t1_single" "$FIX_DIR/fixtures/t5_entry"
wf > "$FIX_DIR/fixtures/t1_single/lib.pion" <<'EOF'
let table : Array[String] = ["a", "b", "c"]

pub extern "C" fn single_get_len() -> Int {
  table.length()
}
EOF
wf > "$FIX_DIR/fixtures/t5_entry/app.pion" <<'EOF'
let items : Array[String] = ["one", "two"]

pub extern "C" fn extra_api() -> Int {
  items.length() + 10
}

pub fn main(world : World) -> Int {
  let args = args_get(world)
  items.length() * 10 + args.length()
}
EOF

p71a_half_a() {
# ----------------------------------------------------------------------------
# 1. T1-single: single-package --emit-staticlib with top-level const + extern "C"
# ----------------------------------------------------------------------------
mkdir -p "$TMP_DIR/t1_single"
"$PIONC" build --release --emit-staticlib "$TMP_DIR/t1_single/libsingle.a" "$FIX_DIR/fixtures/t1_single/lib.pion"
wf > "$TMP_DIR/t1_single/main.c" <<'EOF'
#include <stdio.h>
extern int single_get_len(void);
int main(void) {
  int a = single_get_len();
  int b = single_get_len();
  printf("single=%d,%d\n", a, b);
  return (a == 3 && b == 3) ? 0 : 1;
}
EOF
"$CC_BIN" "$TMP_DIR/t1_single/main.c" "$TMP_DIR/t1_single/libsingle.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t1_single/run"
OUT_S="$("$TMP_DIR/t1_single/run")"
echo "T1-single -> $OUT_S"
[ "$OUT_S" = "single=3,3" ]

# ----------------------------------------------------------------------------
# 2. T1-multi: two-package workspace (dep const -> app extern "C") + idempotency
# ----------------------------------------------------------------------------
mkdir -p "$TMP_DIR/t1_multi/dep/src" "$TMP_DIR/t1_multi/app/src"
wf > "$TMP_DIR/t1_multi/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"
EOF
wf > "$TMP_DIR/t1_multi/dep/src/lib.pion" <<'EOF'
pub let table : Array[String] = ["a", "b", "c"]
EOF
wf > "$TMP_DIR/t1_multi/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
wf > "$TMP_DIR/t1_multi/app/src/lib.pion" <<'EOF'
import "dep"

pub extern "C" fn multi_get_len() -> Int {
  dep::table.length()
}
EOF
"$PIONC" build --release --emit-staticlib "$TMP_DIR/t1_multi/libapp.a" "$TMP_DIR/t1_multi/app"
wf > "$TMP_DIR/t1_multi/main.c" <<'EOF'
#include <stdio.h>
extern int multi_get_len(void);
int main(void) {
  int a = multi_get_len();
  int b = multi_get_len();
  printf("multi=%d,%d\n", a, b);
  return (a == 3 && b == 3) ? 0 : 1;
}
EOF
"$CC_BIN" "$TMP_DIR/t1_multi/main.c" "$TMP_DIR/t1_multi/libapp.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t1_multi/run"
OUT_M="$("$TMP_DIR/t1_multi/run")"
echo "T1-multi -> $OUT_M"
[ "$OUT_M" = "multi=3,3" ]

# ----------------------------------------------------------------------------
# 3. T2: c_sources -O3 in --release, 0 in debug, and user -O0 override
# ----------------------------------------------------------------------------
mkdir -p "$TMP_DIR/t2_opt/src"
wf > "$TMP_DIR/t2_opt/opt_check.c" <<'EOF'
int c_is_optimized(void) {
#ifdef __OPTIMIZE__
  return 1;
#else
  return 0;
#endif
}
EOF
wf > "$TMP_DIR/t2_opt/src/main.pion" <<'EOF'
extern "C" fn c_is_optimized() -> Int

pub fn main(world : World) -> Int {
  io_println(world, "opt=" + unsafe { c_is_optimized() }.to_string())
  0
}
EOF
wf > "$TMP_DIR/t2_opt/pion.toml" <<'EOF'
[package]
name = "t2_opt"
version = "0.1.0"

[link]
c_sources = ["opt_check.c"]
EOF
"$PIONC" build --release -o "$TMP_DIR/t2_opt/bin_rel" "$TMP_DIR/t2_opt"
OUT_REL="$("$TMP_DIR/t2_opt/bin_rel")"
echo "T2 release -> $OUT_REL"
[ "$OUT_REL" = "opt=1" ]

"$PIONC" build -o "$TMP_DIR/t2_opt/bin_dbg" "$TMP_DIR/t2_opt"
OUT_DBG="$("$TMP_DIR/t2_opt/bin_dbg")"
echo "T2 debug   -> $OUT_DBG"
[ "$OUT_DBG" = "opt=0" ]

wf > "$TMP_DIR/t2_opt/pion.toml" <<'EOF'
[package]
name = "t2_opt"
version = "0.1.0"

[link]
c_sources = ["opt_check.c"]
cc_flags = ["-O0"]
EOF
"$PIONC" build --release -o "$TMP_DIR/t2_opt/bin_o0" "$TMP_DIR/t2_opt"
OUT_O0="$("$TMP_DIR/t2_opt/bin_o0")"
echo "T2 -O0     -> $OUT_O0"
[ "$OUT_O0" = "opt=0" ]

# ----------------------------------------------------------------------------
# 4. T3: $AR override, sibling llvm-ar priority, and Android missing-NDK error
# ----------------------------------------------------------------------------
REAL_AR="$(command -v ar)"
wf > "$TMP_DIR/fake_ar.sh" <<EOF
#!/usr/bin/env sh
echo "USED_CUSTOM_AR" > "$TMP_DIR/ar_marker"
exec "$REAL_AR" "\$@"
EOF
chmod +x "$TMP_DIR/fake_ar.sh"
AR="$TMP_DIR/fake_ar.sh" "$PIONC" build --release --emit-staticlib "$TMP_DIR/t3_ar.a" "$FIX_DIR/fixtures/t1_single/lib.pion"
[ -f "$TMP_DIR/ar_marker" ]
echo "T3 custom AR -> OK"

mkdir -p "$TMP_DIR/fake_tc"
wf > "$TMP_DIR/fake_tc/fake-clang" <<EOF
#!/usr/bin/env sh
exec "$CC_BIN" "\$@"
EOF
wf > "$TMP_DIR/fake_tc/llvm-ar" <<EOF
#!/usr/bin/env sh
echo "USED_SIBLING_LLVM_AR" > "$TMP_DIR/llvm_ar_marker"
exec "$REAL_AR" "\$@"
EOF
chmod +x "$TMP_DIR/fake_tc/fake-clang" "$TMP_DIR/fake_tc/llvm-ar"
env -u AR CC="$TMP_DIR/fake_tc/fake-clang" "$PIONC" build --release --emit-staticlib "$TMP_DIR/t3_llvmar.a" "$FIX_DIR/fixtures/t1_single/lib.pion"
[ -f "$TMP_DIR/llvm_ar_marker" ]
echo "T3 sibling llvm-ar -> OK"

mkdir -p "$TMP_DIR/empty_home"
env -u ANDROID_NDK_HOME -u ANDROID_NDK_ROOT -u ANDROID_HOME -u ANDROID_SDK_ROOT -u PION_ANDROID_CC -u CC HOME="$TMP_DIR/empty_home" \
  "$PIONC" build --target android_arm64 --emit-asm "$TMP_DIR/android_ok.s" "$FIX_DIR/fixtures/t1_single/lib.pion"
[ -s "$TMP_DIR/android_ok.s" ]
env -u ANDROID_NDK_HOME -u ANDROID_NDK_ROOT -u ANDROID_HOME -u ANDROID_SDK_ROOT -u PION_ANDROID_CC -u CC HOME="$TMP_DIR/empty_home" \
  "$PIONC" build --target android_arm64 --emit-ssa "$TMP_DIR/android_ok.ssa" "$FIX_DIR/fixtures/t1_single/lib.pion"
[ -s "$TMP_DIR/android_ok.ssa" ]
echo "T3 Android --emit-asm / --emit-ssa without NDK/CC -> OK"

if env -u ANDROID_NDK_HOME -u ANDROID_NDK_ROOT -u ANDROID_HOME -u ANDROID_SDK_ROOT -u PION_ANDROID_CC -u CC HOME="$TMP_DIR/empty_home" \
  "$PIONC" build --target android_arm64 --emit-staticlib "$TMP_DIR/android_fail.a" "$FIX_DIR/fixtures/t1_single/lib.pion" \
  > "$TMP_DIR/android.out" 2> "$TMP_DIR/android.err"; then
  echo "FAIL: android_arm64 without NDK should have failed" >&2
  exit 1
fi
grep -q "requires Android NDK" "$TMP_DIR/android.err"
echo "T3 Android missing NDK error -> OK"

# ----------------------------------------------------------------------------
# 5. T4b/4c: ELF -shared -fPIC WITHOUT -Wl,-Bsymbolic + STV_HIDDEN check
# ----------------------------------------------------------------------------
mkdir -p "$TMP_DIR/t4_shared/dep/src" "$TMP_DIR/t4_shared/app/src"
wf > "$TMP_DIR/t4_shared/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"
EOF
wf > "$TMP_DIR/t4_shared/dep/src/lib.pion" <<'EOF'
pub let base_items : Array[String] = ["x", "y", "z"]
EOF
wf > "$TMP_DIR/t4_shared/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
wf > "$TMP_DIR/t4_shared/app/src/lib.pion" <<'EOF'
import "dep"

pub extern "C" fn push_and_count() -> Int {
  let out : Array[String] = []
  let mut i = 0
  while i < dep::base_items.length() {
    out.push(dep::base_items[i])
    i = i + 1
  }
  out.push("w")
  out.length()
}
EOF
"$PIONC" build --release --emit-staticlib "$TMP_DIR/t4_shared/libapp.a" "$TMP_DIR/t4_shared/app"
"$CC_BIN" -std=c11 -O2 -fPIC -fno-asynchronous-unwind-tables -c "$ROOT_DIR/runtime/pion_rt.c" -o "$TMP_DIR/t4_shared/pion_rt.o"

UNAME_S="$(uname -s)"
if [ "$UNAME_S" = "Linux" ]; then
  # Strictly NO -Wl,-Bsymbolic!
  "$CC_BIN" -shared -fPIC -Wl,--no-undefined \
    -Wl,--whole-archive "$TMP_DIR/t4_shared/libapp.a" -Wl,--no-whole-archive \
    "$TMP_DIR/t4_shared/pion_rt.o" -lm -lpthread \
    -o "$TMP_DIR/t4_shared/libp71a.so"

  if command -v readelf >/dev/null 2>&1; then
    OBJ_SYMS="$(readelf -Ws "$TMP_DIR/t4_shared/pion_rt.o" "$TMP_DIR/t4_shared/libapp.a")"
    for RT_SYM in pion_mt_flag pion_rc_key; do
      echo "$OBJ_SYMS" | grep -E "HIDDEN[[:space:]]+[0-9]+[[:space:]]+${RT_SYM}$" >/dev/null
    done
    echo "$OBJ_SYMS" | grep -E "HIDDEN[[:space:]]+[0-9]+[[:space:]]+pion_pkg_(dep(__[0-9a-f]{8})?|0L[0-9]+_dep_u_u[0-9a-f]{8})_const_base_items$" >/dev/null
    echo "$OBJ_SYMS" | grep -E "DEFAULT[[:space:]]+[0-9]+[[:space:]]+push_and_count$" >/dev/null
    DYN_SYMS="$(readelf --dyn-syms -W "$TMP_DIR/t4_shared/libp71a.so")"
    echo "$DYN_SYMS" | grep -E "DEFAULT[[:space:]]+[0-9]+[[:space:]]+push_and_count$" >/dev/null
    if echo "$DYN_SYMS" | grep -E "pion_(mt_flag|rc_key)$|pion_pkg_(dep(__[0-9a-f]{8})?|0L[0-9]+_dep_u_u[0-9a-f]{8})_const_base_items$" >/dev/null; then
      echo "FAIL: internal hidden symbols leaked into .dynsym" >&2
      exit 1
    fi
    echo "T4b/4c readelf visibility (HIDDEN pion_mt_flag, pion_rc_key & pion_pkg_*, DEFAULT push_and_count) -> OK"
  fi

  wf > "$TMP_DIR/t4_shared/dl_host.c" <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char **argv) {
  void *h = dlopen(argv[1], RTLD_NOW);
  if (!h) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
  int (*fn)(void) = (int (*)(void))dlsym(h, "push_and_count");
  if (!fn) { fprintf(stderr, "dlsym: %s\n", dlerror()); return 3; }
  int r1 = fn();
  int r2 = fn();
  printf("shared=%d,%d\n", r1, r2);
  dlclose(h);
  return (r1 == 4 && r2 == 4) ? 0 : 1;
}
EOF
  "$CC_BIN" "$TMP_DIR/t4_shared/dl_host.c" -ldl -o "$TMP_DIR/t4_shared/dl_host"
  OUT_SH="$("$TMP_DIR/t4_shared/dl_host" "$TMP_DIR/t4_shared/libp71a.so")"
  echo "T4b/4c -shared (no -Bsymbolic) dlopen -> $OUT_SH"
  [ "$OUT_SH" = "shared=4,4" ]

  # T4d: --emit-cdylib with an exported `extern "C"` function whose raw C pointer
  # is taken via `c_fn_ptr(...)` inside Pion (issue #267: emits a PC-relative
  # relocation R_AARCH64_ADR_PREL_PG_HI21 / R_X86_64_PC32 against DEFAULT-visibility
  # `cdylib_cb`, requiring -Wl,-Bsymbolic on ELF cdylibs). Also checks that a same-named
  # host definition does not interpose the DSO's internal call (-Wl,-Bsymbolic ABI).
  mkdir -p "$TMP_DIR/t4d_cdylib/src"
  wf > "$TMP_DIR/t4d_cdylib/cb_call.c" <<'EOF'
typedef int (*cb_t)(int);
int t4d_invoke_c_cb(void *fp, int x) {
  return ((cb_t)fp)(x);
}
EOF
  wf > "$TMP_DIR/t4d_cdylib/pion.toml" <<'EOF'
[package]
name = "t4d_cdylib"
version = "0.1.0"

[link]
c_sources = ["cb_call.c"]
EOF
  wf > "$TMP_DIR/t4d_cdylib/src/lib.pion" <<'EOF'
extern "C" fn t4d_invoke_c_cb(fp : Ptr, x : Int) -> Int

pub extern "C" fn cdylib_cb(x : Int) -> Int {
  x * 3 + 1
}

pub extern "C" fn cdylib_entry(v : Int) -> Int {
  unsafe { t4d_invoke_c_cb(c_fn_ptr(cdylib_cb), v) } + unsafe { cdylib_cb(2) }
}
EOF
  "$PIONC" build --release --target android_arm64 --emit-asm "$TMP_DIR/t4d_cdylib/libt4d_arm64.s" "$TMP_DIR/t4d_cdylib/src/lib.pion"
  grep -E "adrp[[:space:]]+[^,]+,[[:space:]]*cdylib_cb" "$TMP_DIR/t4d_cdylib/libt4d_arm64.s" >/dev/null
  "$PIONC" build --release --emit-staticlib "$TMP_DIR/t4d_cdylib/libt4d.a" "$TMP_DIR/t4d_cdylib"
  if command -v readelf >/dev/null 2>&1; then
    readelf -rW "$TMP_DIR/t4d_cdylib/libt4d.a" | grep -E "(R_AARCH64_ADR_PREL_PG_HI21|R_X86_64_PC32|R_X86_64_REX_GOTPCRELX|R_X86_64_GOTPCREL).*cdylib_cb" >/dev/null
  fi
  "$PIONC" build --release --emit-cdylib "$TMP_DIR/t4d_cdylib/libt4d.so" "$TMP_DIR/t4d_cdylib"
  if command -v readelf >/dev/null 2>&1; then
    readelf -d "$TMP_DIR/t4d_cdylib/libt4d.so" | grep -E "SYMBOLIC" >/dev/null
    DYN_T4D="$(readelf --dyn-syms -W "$TMP_DIR/t4d_cdylib/libt4d.so")"
    echo "$DYN_T4D" | grep -E "DEFAULT[[:space:]]+[0-9]+[[:space:]]+cdylib_entry$" >/dev/null
    echo "$DYN_T4D" | grep -E "DEFAULT[[:space:]]+[0-9]+[[:space:]]+cdylib_cb$" >/dev/null
  fi
  wf > "$TMP_DIR/t4d_cdylib/dl_cdylib.c" <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
/* Same-named host symbol must NOT interpose cdylib's internal -Wl,-Bsymbolic call. */
int cdylib_cb(int x) { return -999 - x; }
int main(int argc, char **argv) {
  void *h = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);
  if (!h) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
  int (*fn)(int) = (int (*)(int))dlsym(h, "cdylib_entry");
  if (!fn) { fprintf(stderr, "dlsym: %s\n", dlerror()); return 3; }
  int r = fn(10);
  printf("cdylib=%d host=%d\n", r, cdylib_cb(1));
  dlclose(h);
  return (r == 38 && cdylib_cb(1) == -1000) ? 0 : 1;
}
EOF
  "$CC_BIN" -rdynamic "$TMP_DIR/t4d_cdylib/dl_cdylib.c" -ldl -o "$TMP_DIR/t4d_cdylib/dl_cdylib"
  OUT_CDYLIB="$("$TMP_DIR/t4d_cdylib/dl_cdylib" "$TMP_DIR/t4d_cdylib/libt4d.so")"
  echo "T4d --emit-cdylib (-Wl,-Bsymbolic + c_fn_ptr extern C + host same-name isolation) -> $OUT_CDYLIB"
  [ "$OUT_CDYLIB" = "cdylib=38 host=-1000" ]
fi

# ----------------------------------------------------------------------------
# 6. #5: --entry-symbol <name> & --no-main (plus mutual exclusion & validation)
# ----------------------------------------------------------------------------
mkdir -p "$TMP_DIR/t5_entry"

# Mutual exclusion
if "$PIONC" build --entry-symbol invar_entry --no-main --emit-staticlib "$TMP_DIR/t5_entry/bad.a" "$FIX_DIR/fixtures/t5_entry/app.pion" 2>"$TMP_DIR/t5_entry/err1"; then
  echo "FAIL: --entry-symbol + --no-main should fail" >&2
  exit 1
fi
grep -q "mutually exclusive" "$TMP_DIR/t5_entry/err1"

# Invalid identifier
if "$PIONC" build --entry-symbol 123bad --emit-staticlib "$TMP_DIR/t5_entry/bad2.a" "$FIX_DIR/fixtures/t5_entry/app.pion" 2>"$TMP_DIR/t5_entry/err2"; then
  echo "FAIL: invalid --entry-symbol should fail" >&2
  exit 1
fi
grep -q "invalid --entry-symbol" "$TMP_DIR/t5_entry/err2"

# --entry-symbol invar_entry
"$PIONC" build --release --entry-symbol invar_entry --emit-staticlib "$TMP_DIR/t5_entry/libentry.a" "$FIX_DIR/fixtures/t5_entry/app.pion"
wf > "$TMP_DIR/t5_entry/host_entry.c" <<'EOF'
#include <stdio.h>
extern int invar_entry(int argc, char **argv);
int main(int argc, char **argv) {
  int r = invar_entry(argc, argv);
  printf("entry=%d\n", r);
  return (r == 20 + argc) ? 0 : 1;
}
EOF
"$CC_BIN" "$TMP_DIR/t5_entry/host_entry.c" "$TMP_DIR/t5_entry/libentry.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t5_entry/run_entry"
OUT_E="$("$TMP_DIR/t5_entry/run_entry" foo bar)"
echo "#5 --entry-symbol -> $OUT_E"
[ "$OUT_E" = "entry=23" ]

# --no-main (links cleanly with C host main() without duplicate main symbol)
"$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/t5_entry/libnomain.a" "$FIX_DIR/fixtures/t5_entry/app.pion"
wf > "$TMP_DIR/t5_entry/host_nomain.c" <<'EOF'
#include <stdio.h>
extern int extra_api(void);
int main(void) {
  int r = extra_api();
  printf("nomain=%d\n", r);
  return (r == 12) ? 0 : 1;
}
EOF
"$CC_BIN" "$TMP_DIR/t5_entry/host_nomain.c" "$TMP_DIR/t5_entry/libnomain.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t5_entry/run_nomain"
OUT_N="$("$TMP_DIR/t5_entry/run_nomain")"
echo "#5 --no-main -> $OUT_N"
[ "$OUT_N" = "nomain=12" ]

# ----------------------------------------------------------------------------
# 7. --init-symbol <name>: validation, standalone vs workspace member stability,
#    transitive dep const init + idempotency, CAS isolation, unit-mode, cdylib, wasm32
# ----------------------------------------------------------------------------
mkdir -p "$TMP_DIR/t6_init"

# Validation errors
if "$PIONC" build --no-main --init-symbol 2>"$TMP_DIR/t6_init/err_missing"; then
  echo "FAIL: missing --init-symbol value should fail" >&2; exit 1
fi
grep -q "requires a symbol name" "$TMP_DIR/t6_init/err_missing"

if "$PIONC" build --no-main --init-symbol= --emit-staticlib "$TMP_DIR/t6_init/bad.a" "$FIX_DIR/fixtures/t5_entry/app.pion" 2>"$TMP_DIR/t6_init/err_empty"; then
  echo "FAIL: empty --init-symbol= should fail" >&2; exit 1
fi
grep -q "invalid --init-symbol" "$TMP_DIR/t6_init/err_empty"

if "$PIONC" build --no-main --init-symbol 123bad --emit-staticlib "$TMP_DIR/t6_init/bad.a" "$FIX_DIR/fixtures/t5_entry/app.pion" 2>"$TMP_DIR/t6_init/err_ident"; then
  echo "FAIL: invalid --init-symbol should fail" >&2; exit 1
fi
grep -q "invalid --init-symbol" "$TMP_DIR/t6_init/err_ident"

if "$PIONC" build --no-main --init-symbol pion_pkg_bad --emit-staticlib "$TMP_DIR/t6_init/bad.a" "$FIX_DIR/fixtures/t5_entry/app.pion" 2>"$TMP_DIR/t6_init/err_res"; then
  echo "FAIL: reserved prefix --init-symbol should fail" >&2; exit 1
fi
grep -q "reserved compiler-internal prefix" "$TMP_DIR/t6_init/err_res"

if "$PIONC" build --init-symbol main --emit-staticlib "$TMP_DIR/t6_init/bad.a" "$FIX_DIR/fixtures/t5_entry/app.pion" 2>"$TMP_DIR/t6_init/err_eq_main"; then
  echo "FAIL: --init-symbol main without --no-main should fail" >&2; exit 1
fi
grep -q "cannot equal the entry symbol" "$TMP_DIR/t6_init/err_eq_main"

if "$PIONC" build --entry-symbol my_e --init-symbol my_e --emit-staticlib "$TMP_DIR/t6_init/bad.a" "$FIX_DIR/fixtures/t5_entry/app.pion" 2>"$TMP_DIR/t6_init/err_eq_ent"; then
  echo "FAIL: --init-symbol == --entry-symbol should fail" >&2; exit 1
fi
grep -q "cannot equal the entry symbol" "$TMP_DIR/t6_init/err_eq_ent"

if "$PIONC" build --target wasm32 --wasm-plugin --init-symbol pion_plugin_alloc "$FIX_DIR/fixtures/t5_entry/app.pion" -o "$TMP_DIR/t6_init/bad.wasm" 2>"$TMP_DIR/t6_init/err_wplug"; then
  echo "FAIL: --init-symbol colliding with --wasm-plugin export should fail" >&2; exit 1
fi
grep -q "reserved Wasm32 export" "$TMP_DIR/t6_init/err_wplug"

for BAD_PFX in pion_const_boot pion_eq_boot pion_freeze_boot pion_consts_inited pion_init_consts_body; do
  if "$PIONC" build --no-main --init-symbol "$BAD_PFX" "$FIX_DIR/fixtures/t5_entry/app.pion" -o "$TMP_DIR/t6_init/bad_$BAD_PFX" 2>"$TMP_DIR/t6_init/err_$BAD_PFX"; then
    echo "FAIL: --init-symbol $BAD_PFX should fail" >&2; exit 1
  fi
  grep -q "reserved compiler-internal prefix" "$TMP_DIR/t6_init/err_$BAD_PFX"
done

for BAD_RT in pion_enter_mt pion_mt_flag pion_rc_key; do
  if "$PIONC" build --no-main --init-symbol "$BAD_RT" "$FIX_DIR/fixtures/t5_entry/app.pion" -o "$TMP_DIR/t6_init/bad_rt_$BAD_RT" 2>"$TMP_DIR/t6_init/err_rt_$BAD_RT"; then
    echo "FAIL: --init-symbol $BAD_RT should fail" >&2; exit 1
  fi
  grep -q "reserved Pion runtime symbol" "$TMP_DIR/t6_init/err_rt_$BAD_RT"
done

for BAD_WASM in memory __heap_base __indirect_function_table; do
  if "$PIONC" build --target wasm32 --no-main --init-symbol "$BAD_WASM" "$FIX_DIR/fixtures/t5_entry/app.pion" -o "$TMP_DIR/t6_init/bad_$BAD_WASM.wasm" 2>"$TMP_DIR/t6_init/err_$BAD_WASM"; then
    echo "FAIL: --init-symbol $BAD_WASM on wasm32 should fail" >&2; exit 1
  fi
  grep -q "reserved Wasm32 export" "$TMP_DIR/t6_init/err_$BAD_WASM"
done

# (d2) Real multi-file unit-mode build (plain executable with --jobs 2):
# switching --init-symbol A -> B must HIT unit 1 and only MISS unit 0, and reject extern "C" collisions.
mkdir -p "$TMP_DIR/t6_init/unit_pkg"
wf > "$TMP_DIR/t6_init/unit_pkg/u0.pion" <<'EOF'
let u0_val : Int = u1_helper(19)
fn main() -> Int {
  u0_val - 42
}
EOF
wf > "$TMP_DIR/t6_init/unit_pkg/u1.pion" <<'EOF'
pub extern "C" fn unit_c_api() -> Int { 88 }
fn u1_helper(x : Int) -> Int { x + 23 }
EOF
T6_UNIT_CAS="$TMP_DIR/t6_init/cas_unit"
PION_CACHE_DIR="$T6_UNIT_CAS" "$PIONC" build --release --jobs 2 --init-symbol unit_init_a \
  --diag-compile="$TMP_DIR/t6_init/u_diag_a1.json" \
  -o "$TMP_DIR/t6_init/unit_bin_a1" "$TMP_DIR/t6_init/unit_pkg"
"$TMP_DIR/t6_init/unit_bin_a1"
PION_CACHE_DIR="$T6_UNIT_CAS" "$PIONC" build --release --jobs 2 --init-symbol unit_init_b \
  --diag-compile="$TMP_DIR/t6_init/u_diag_b.json" \
  -o "$TMP_DIR/t6_init/unit_bin_b" "$TMP_DIR/t6_init/unit_pkg"
"$TMP_DIR/t6_init/unit_bin_b"
python3 -S - "$TMP_DIR/t6_init/u_diag_b.json" "$T6_UNIT_CAS" <<'PY'
import glob, json, subprocess, sys
diag = json.load(open(sys.argv[1]))
cas = diag.get("cas", {})
hits = cas.get("hit", 0)
misses = cas.get("miss", 0)
assert cas.get("scope") == "native_units", f"expected native_units scope, got {cas}"
assert hits == 1 and misses == 1, f"expected partial unit CAS hit (unit 1 hit, unit 0 miss), got {cas}"
objs = glob.glob(sys.argv[2] + "/obj/*.o")
nm_all = ""
for o in objs:
    r = subprocess.run(["nm", o], capture_output=True, text=True)
    nm_all += r.stdout + "\n"
assert "unit_init_a" in nm_all and "unit_init_b" in nm_all, "missing unit_init_a / unit_init_b in CAS unit objects"
print(f"#6 --init-symbol unit-mode CAS ok (scope=native_units, hit={hits}, miss={misses})")
PY
set +e
PION_CACHE_DIR="$T6_UNIT_CAS" "$PIONC" build --release --jobs 2 --init-symbol unit_c_api \
  -o "$TMP_DIR/t6_init/unit_bin_col" "$TMP_DIR/t6_init/unit_pkg" 2>"$TMP_DIR/t6_init/err_ucol.txt"
RC_UCOL=$?
set -e
[ "$RC_UCOL" -ne 0 ]
grep -q "collides with" "$TMP_DIR/t6_init/err_ucol.txt"
}

p71a_half_b() {
mkdir -p "$TMP_DIR/t6_init"
# Consistency check: every global defined pion_*/__pion_* symbol in actual $RT_LIB must be rejected
# by CLI validation (verified against a valid positive control using the exact same --emit-staticlib command).
python3 -S - "$PIONC" "$RT_LIB" "$FIX_DIR/fixtures/t5_entry/app.pion" "$TMP_DIR/t6_init/rt_chk.a" "$TMP_DIR/t6_init/cas_rtchk" <<'PY'
import os, subprocess, sys
pionc, rt_lib, src, out_a, cas_dir = sys.argv[1:6]
env = dict(os.environ, PION_CACHE_DIR=cas_dir)
ctrl = subprocess.run([pionc, "build", "--no-main", "--init-symbol", "valid_rt_ctrl_init", "--emit-staticlib", out_a, src],
                      env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
assert ctrl.returncode == 0, f"positive control failed: {ctrl.stderr}"
nm_out = subprocess.check_output(["nm", "-g", rt_lib], text=True, stderr=subprocess.DEVNULL)
syms = set()
for ln in nm_out.splitlines():
    parts = ln.split()
    if len(parts) >= 3 and len(parts[1]) == 1 and parts[1].isupper() and parts[1] != "U":
        sym = parts[2]
        if sym.startswith("_pion_") or sym.startswith("___pion_"):
            sym = sym[1:]
        if sym.startswith("pion_") or sym.startswith("__pion_"):
            syms.add(sym)
assert len(syms) >= 100, f"expected >=100 runtime symbols from {rt_lib}, got {len(syms)}"
leaked = []
bad_diag = []
for sym in sorted(syms):
    r = subprocess.run([pionc, "build", "--no-main", "--init-symbol", sym, "--emit-staticlib", out_a, src],
                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if r.returncode == 0:
        leaked.append(sym)
    elif sym not in r.stderr or ("reserved Pion runtime symbol" not in r.stderr and "reserved compiler-internal prefix" not in r.stderr):
        bad_diag.append((sym, r.stderr.strip()))
assert not leaked, f"runtime symbols accepted by --init-symbol: {leaked}"
assert not bad_diag, f"unexpected rejection diagnostic (must reject at CLI validation): {bad_diag[:5]}"
print(f"#6 --init-symbol runtime symbol consistency ok ({len(syms)}/{len(syms)} rejected + control ok)")
PY

# Multi-package standalone -> moved into [workspace] members: exact same --init-symbol works!
mkdir -p "$TMP_DIR/t6_init/ws/dep_cfg/src" "$TMP_DIR/t6_init/ws/packages/core_runtime/src"
wf > "$TMP_DIR/t6_init/ws/dep_cfg/pion.toml" <<'EOF'
[package]
name = "dep_cfg"
version = "0.1.0"
EOF
wf > "$TMP_DIR/t6_init/ws/dep_cfg/src/lib.pion" <<'EOF'
extern "C" fn host_bump_dep_init() -> Int = "host_bump_dep_init"
pub let dep_val : Int = unsafe { host_bump_dep_init() } * 100
EOF
wf > "$TMP_DIR/t6_init/ws/packages/core_runtime/pion.toml" <<'EOF'
[package]
name = "core_runtime"
version = "0.1.0"

[dependencies]
dep_cfg = { path = "../../dep_cfg" }
EOF
wf > "$TMP_DIR/t6_init/ws/packages/core_runtime/src/lib.pion" <<'EOF'
import "dep_cfg"

extern "C" fn host_bump_root_init() -> Int = "host_bump_root_init"
let root_val : Int = dep_cfg::dep_val + unsafe { host_bump_root_init() } * 7

pub extern "C" fn rt_read_val() -> Int {
  root_val
}
EOF

wf > "$TMP_DIR/t6_init/host_init.c" <<'EOF'
#include <stdio.h>
static int dep_inits = 0;
static int root_inits = 0;
int host_bump_dep_init(void) { return ++dep_inits; }
int host_bump_root_init(void) { return ++root_inits; }
extern void pion_core_runtime_init_consts(void);
extern int rt_read_val(void);
int main(void) {
  if (dep_inits != 0 || root_inits != 0) return 2;
  pion_core_runtime_init_consts();
  if (dep_inits != 1 || root_inits != 1) return 3;
  // Second call must be idempotent.
  pion_core_runtime_init_consts();
  if (dep_inits != 1 || root_inits != 1) return 4;
  int v = rt_read_val();
  printf("init=%d,%d,%d\n", dep_inits, root_inits, v);
  return (dep_inits == 1 && root_inits == 1 && v == 107) ? 0 : 1;
}
EOF

T6_CAS="$TMP_DIR/t6_init/cas"
# (a) Standalone package (not in any [workspace])
PION_CACHE_DIR="$T6_CAS" "$PIONC" build --release --no-main --init-symbol pion_core_runtime_init_consts \
  --emit-staticlib "$TMP_DIR/t6_init/libcr_standalone.a" "$TMP_DIR/t6_init/ws/packages/core_runtime"
"$CC_BIN" "$TMP_DIR/t6_init/host_init.c" "$TMP_DIR/t6_init/libcr_standalone.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t6_init/run_standalone"
OUT_S="$("$TMP_DIR/t6_init/run_standalone")"
echo "#6 --init-symbol standalone -> $OUT_S"
[ "$OUT_S" = "init=1,1,107" ]

# (b) Same package added to enclosing [workspace] members (mangle prefix changes, --init-symbol stays stable!)
wf > "$TMP_DIR/t6_init/ws/pion.toml" <<'EOF'
[workspace]
members = ["dep_cfg", "packages/core_runtime"]
EOF
PION_CACHE_DIR="$T6_CAS" "$PIONC" build --release --jobs 2 --no-main --init-symbol=pion_core_runtime_init_consts \
  --emit-staticlib "$TMP_DIR/t6_init/libcr_ws.a" "$TMP_DIR/t6_init/ws/packages/core_runtime"
"$CC_BIN" "$TMP_DIR/t6_init/host_init.c" "$TMP_DIR/t6_init/libcr_ws.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t6_init/run_ws"
OUT_W="$("$TMP_DIR/t6_init/run_ws")"
echo "#6 --init-symbol workspace member -> $OUT_W"
[ "$OUT_W" = "init=1,1,107" ]

# (c) Shared CAS isolation: changing --init-symbol on the SAME CAS exports the new symbol
PION_CACHE_DIR="$T6_CAS" "$PIONC" build --release --no-main --init-symbol alt_core_init \
  --emit-staticlib "$TMP_DIR/t6_init/libcr_alt.a" "$TMP_DIR/t6_init/ws/packages/core_runtime"
sed 's/pion_core_runtime_init_consts/alt_core_init/g' "$TMP_DIR/t6_init/host_init.c" > "$TMP_DIR/t6_init/host_alt.c"
"$CC_BIN" "$TMP_DIR/t6_init/host_alt.c" "$TMP_DIR/t6_init/libcr_alt.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t6_init/run_alt"
OUT_A="$("$TMP_DIR/t6_init/run_alt")"
echo "#6 --init-symbol CAS isolation -> $OUT_A"
[ "$OUT_A" = "init=1,1,107" ]

# (d) Multi-file single-package staticlib + real unit-mode executable (CAS unit-0 isolation) + dep/unit collision checks + 0-const no-op
mkdir -p "$TMP_DIR/t6_init/mf_pkg" "$TMP_DIR/t6_init/noconst" "$TMP_DIR/t6_init/unit_pkg" "$TMP_DIR/t6_init/dep_col/dep_api_pkg" "$TMP_DIR/t6_init/dep_col/root_pkg"
wf > "$TMP_DIR/t6_init/mf_pkg/a.pion" <<'EOF'
pub extern "C" fn mf_get() -> Int { mf_c }
EOF
wf > "$TMP_DIR/t6_init/mf_pkg/b.pion" <<'EOF'
extern "C" fn host_bump_mf() -> Int = "host_bump_mf"
let mf_c : Int = unsafe { host_bump_mf() } + 40
EOF
PION_CACHE_DIR="$T6_CAS" "$PIONC" build --release --no-main --init-symbol mf_init_fn \
  --emit-staticlib "$TMP_DIR/t6_init/libmf.a" "$TMP_DIR/t6_init/mf_pkg"
wf > "$TMP_DIR/t6_init/host_mf.c" <<'EOF'
#include <stdio.h>
static int mf_inits = 0;
int host_bump_mf(void) { return ++mf_inits; }
extern void mf_init_fn(void);
extern int mf_get(void);
int main(void) {
  mf_init_fn();
  mf_init_fn();
  int v = mf_get();
  printf("mf=%d,%d\n", mf_inits, v);
  return (mf_inits == 1 && v == 41) ? 0 : 1;
}
EOF
"$CC_BIN" "$TMP_DIR/t6_init/host_mf.c" "$TMP_DIR/t6_init/libmf.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t6_init/run_mf"
OUT_MF="$("$TMP_DIR/t6_init/run_mf")"
echo "#6 --init-symbol multi-file staticlib -> $OUT_MF"
[ "$OUT_MF" = "mf=1,41" ]

# (d3) Multi-package collision: --init-symbol colliding with dep's `pub extern "C"` must fail cleanly
wf > "$TMP_DIR/t6_init/dep_col/dep_api_pkg/pion.toml" <<'EOF'
[package]
name = "dep_api_pkg"
version = "0.1.0"
EOF
wf > "$TMP_DIR/t6_init/dep_col/dep_api_pkg/lib.pion" <<'EOF'
pub extern "C" fn dep_api() -> Int { 37 }
EOF
wf > "$TMP_DIR/t6_init/dep_col/root_pkg/pion.toml" <<'EOF'
[package]
name = "root_pkg"
version = "0.1.0"

[dependencies]
dep_api_pkg = { path = "../dep_api_pkg" }
EOF
wf > "$TMP_DIR/t6_init/dep_col/root_pkg/lib.pion" <<'EOF'
import "dep_api_pkg"
pub extern "C" fn root_ok() -> Int { unsafe { dep_api_pkg::dep_api() } }
EOF
set +e
PION_CACHE_DIR="$T6_CAS" "$PIONC" build --release --jobs 2 --no-main --init-symbol dep_api \
  --emit-staticlib "$TMP_DIR/t6_init/libdepcol.a" "$TMP_DIR/t6_init/dep_col/root_pkg" 2>"$TMP_DIR/t6_init/err_depcol.txt"
RC_DEPCOL=$?
set -e
[ "$RC_DEPCOL" -ne 0 ]
grep -q "collides with" "$TMP_DIR/t6_init/err_depcol.txt"
echo "#6 --init-symbol dep extern \"C\" collision rejected cleanly"

wf > "$TMP_DIR/t6_init/noconst/nc.pion" <<'EOF'
pub extern "C" fn nc_add(x : Int) -> Int { x + 5 }
EOF
PION_CACHE_DIR="$T6_CAS" "$PIONC" build --release --no-main --init-symbol nc_noop_init \
  --emit-staticlib "$TMP_DIR/t6_init/libnc.a" "$TMP_DIR/t6_init/noconst/nc.pion"
wf > "$TMP_DIR/t6_init/host_nc.c" <<'EOF'
#include <stdio.h>
extern void nc_noop_init(void);
extern int nc_add(int);
int main(void) {
  nc_noop_init();
  int v = nc_add(7);
  printf("nc=%d\n", v);
  return (v == 12) ? 0 : 1;
}
EOF
"$CC_BIN" "$TMP_DIR/t6_init/host_nc.c" "$TMP_DIR/t6_init/libnc.a" "$RT_LIB" -lm -lpthread -o "$TMP_DIR/t6_init/run_nc"
OUT_NC="$("$TMP_DIR/t6_init/run_nc")"
echo "#6 --init-symbol 0-const noop -> $OUT_NC"
[ "$OUT_NC" = "nc=12" ]

# (e) --emit-cdylib exports --init-symbol (verified via dlopen/dlsym on Linux & macOS)
CDY_EXT="so"
CDY_DL_FLAGS="-ldl"
if [ "$(uname -s)" = "Darwin" ]; then
  CDY_EXT="dylib"
  CDY_DL_FLAGS=""
fi
PION_CACHE_DIR="$T6_CAS" "$PIONC" build --release --no-main --init-symbol nc_cdy_init \
  --emit-cdylib "$TMP_DIR/t6_init/libnc_cdy.$CDY_EXT" "$TMP_DIR/t6_init/noconst/nc.pion"
wf > "$TMP_DIR/t6_init/host_cdy.c" <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char **argv) {
  void *h = dlopen(argv[1], RTLD_NOW);
  if (!h) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
  void (*init_fn)(void) = (void (*)(void))dlsym(h, "nc_cdy_init");
  int (*add_fn)(int) = (int (*)(int))dlsym(h, "nc_add");
  if (!init_fn || !add_fn) { fprintf(stderr, "dlsym failed\n"); return 3; }
  init_fn();
  int v = add_fn(7);
  printf("nc=%d\n", v);
  dlclose(h);
  return (v == 12) ? 0 : 1;
}
EOF
"$CC_BIN" "$TMP_DIR/t6_init/host_cdy.c" $CDY_DL_FLAGS -o "$TMP_DIR/t6_init/run_cdy"
OUT_CDY="$("$TMP_DIR/t6_init/run_cdy" "$TMP_DIR/t6_init/libnc_cdy.$CDY_EXT")"
echo "#6 --init-symbol cdylib -> $OUT_CDY"
[ "$OUT_CDY" = "nc=12" ]

# (d4) Single-file profiling path (`--profile=alloc`) must also enforce C ABI collision check
wf > "$TMP_DIR/t6_init/prof_col.pion" <<'EOF'
extern "C" fn hook() -> Unit = "host_hook"
pub extern "C" fn run_hook() -> Int { unsafe { hook() }; 1 }
EOF
set +e
PION_CACHE_DIR="$T6_CAS" "$PIONC" build --release --no-main --init-symbol host_hook \
  --emit-staticlib "$TMP_DIR/t6_init/libprofcol1.a" "$TMP_DIR/t6_init/prof_col.pion" 2>"$TMP_DIR/t6_init/err_pcol1.txt"
RC_PCOL1=$?
PION_CACHE_DIR="$T6_CAS" PION_RT_PROF_LIB="$RT_LIB" "$PIONC" build --release --profile=alloc --no-main --init-symbol host_hook \
  --emit-staticlib "$TMP_DIR/t6_init/libprofcol2.a" "$TMP_DIR/t6_init/prof_col.pion" 2>"$TMP_DIR/t6_init/err_pcol2.txt"
RC_PCOL2=$?
set -e
[ "$RC_PCOL1" -ne 0 ] && [ "$RC_PCOL2" -ne 0 ]
grep -q "collides with" "$TMP_DIR/t6_init/err_pcol1.txt"
grep -q "collides with" "$TMP_DIR/t6_init/err_pcol2.txt"
echo "#6 --init-symbol profiled single-file extern \"C\" collision rejected cleanly"

# (f) Wasm32 --no-main --init-symbol exports custom init symbol cleanly, rejects extern/import collisions,
# and preserves existing Wasm programs without --init-symbol where #wasm_import shares a C symbol with an export.
wf > "$TMP_DIR/t6_init/wasm_col.pion" <<'EOF'
#wasm_import("host", "host_hook")
extern "C" fn host_hook() -> Int

pub extern "C" fn get_answer() -> Int { unsafe { host_hook() } + 41 }
EOF
set +e
PION_CACHE_DIR="$T6_CAS" PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --no-main \
  --init-symbol get_answer "$TMP_DIR/t6_init/wasm_col.pion" -o "$TMP_DIR/t6_init/wcol1.wasm" 2>"$TMP_DIR/t6_init/err_wcol1.txt"
RC_WCOL1=$?
PION_CACHE_DIR="$T6_CAS" PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --no-main \
  --init-symbol host_hook "$TMP_DIR/t6_init/wasm_col.pion" -o "$TMP_DIR/t6_init/wcol2.wasm" 2>"$TMP_DIR/t6_init/err_wcol2.txt"
RC_WCOL2=$?
set -e
[ "$RC_WCOL1" -ne 0 ] && [ "$RC_WCOL2" -ne 0 ]
grep -q "collides with" "$TMP_DIR/t6_init/err_wcol1.txt"
grep -q "collides with" "$TMP_DIR/t6_init/err_wcol2.txt"

if command -v node >/dev/null 2>&1; then
  PION_CACHE_DIR="$T6_CAS" PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --no-main \
    --init-symbol wasm_custom_init "$FIX_DIR/fixtures/t5_entry/app.pion" -o "$TMP_DIR/t6_init/app_init.wasm"
  node -e '
    const fs = require("fs");
    const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
    const exps = WebAssembly.Module.exports(mod).map(e => e.name);
    if (!exps.includes("wasm_custom_init")) { console.error("missing wasm_custom_init:", exps); process.exit(1); }
    if (!exps.includes("extra_api")) { console.error("missing extra_api:", exps); process.exit(1); }
    if (exps.includes("main")) { console.error("unexpected main export:", exps); process.exit(1); }
    console.log("#6 --init-symbol wasm32 exports ok:", exps.filter(x => x === "wasm_custom_init" || x === "extra_api").join(","));
  ' "$TMP_DIR/t6_init/app_init.wasm"

  # Existing Wasm compatibility without --init-symbol (Astra R2 P2 regression)
  wf > "$TMP_DIR/t6_init/wasm_compat.pion" <<'EOF'
#wasm_import("host", "via_host")
extern "C" fn via_host() -> Int = "stable"

pub extern "C" fn stable() -> Int { 41 }
pub extern "C" fn answer() -> Int { unsafe { via_host() } + 1 }
EOF
  PION_CACHE_DIR="$T6_CAS" PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --no-main \
    "$TMP_DIR/t6_init/wasm_compat.pion" -o "$TMP_DIR/t6_init/wasm_compat.wasm"
  node -e '
    const fs = require("fs");
    const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
    const inst = new WebAssembly.Instance(mod, { host: { via_host: () => 41 }, pion_rt: { __pion_rt_abi_v6: () => {} } });
    const s = inst.exports.stable();
    const a = inst.exports.answer();
    if (s !== 41 || a !== 42) { console.error("unexpected compat result:", s, a); process.exit(1); }
    console.log("#6 wasm32 compat without --init-symbol ok:", s, a);
  ' "$TMP_DIR/t6_init/wasm_compat.wasm"
fi
}

e2e_pair p71a_half_a p71a_half_b

echo "PASS: p71a_staticlib_android"
