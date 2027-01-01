#!/bin/sh
# End-to-end verification of toolchain-bundled precompiled std C `.o` objects:
#   1. Packages the toolchain with scripts/package-release.sh and unpacks it.
#   2. Empty-cache build of a std/fs app with PION_CAS_TRACE=1 hits PREBUILT
#      for fs_posix.c with 0 cc -c invocations on std C sources.
#   3. Every mismatch falls back silently to compiling with cc:
#      PION_NO_PREBUILT_STD_C=1, custom CC, CFLAGS, [link.dep.fs] cc_flags,
#      --profile (its C has frame pointers and PION_PROF),
#      tampered std/fs/csrc/fs_posix.c, tampered std/ioerr/csrc/pion_ioerr.h,
#      and a corrupted bundled .o file.
#
# Usage:
#   sh tests/e2e/prebuilt_std_c_obj/run_e2e.sh <pionc>
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  */*) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
PRE_BG_PIDS=""
cleanup_pre() {
  for _p in $PRE_BG_PIDS; do
    [ -n "$_p" ] || continue
    kill "$_p" >/dev/null 2>&1 || true
    wait "$_p" >/dev/null 2>&1 || true
  done
  rm -rf "$TMP_DIR"
}
trap cleanup_pre EXIT

fail() {
  echo "FAIL (prebuilt_std_c_obj): $*" >&2
  exit 1
}

echo "=== E2E: prebuilt std C objects ==="

# Package using the given pionc and its sibling qbe / runtime archives, or reuse
# the shared archive produced by scripts/test-linux.sh when configured.
SHARED_REL_DIR="${PION_E2E_RELEASE_DIR:-}"
SHARED_REL_ARCHIVE="${PION_E2E_RELEASE_ARCHIVE:-}"
SHARED_REL_LOG="${PION_E2E_RELEASE_LOG:-}"
SHARED_REL_READY="${PION_E2E_RELEASE_READY:-}"
ARCHIVE=""
PKG_LOG="$TMP_DIR/pkg.log"
EXPECT_STRIPPED_PAIR=0
if [ -n "$SHARED_REL_LOG" ] &&
   { { [ -n "$SHARED_REL_ARCHIVE" ] && { [ -n "$SHARED_REL_READY" ] || { [ -s "$SHARED_REL_ARCHIVE" ] && [ -s "$SHARED_REL_LOG" ]; }; }; } ||
     { [ -n "$SHARED_REL_DIR" ] && { [ -n "$SHARED_REL_READY" ] || { [ -d "$SHARED_REL_DIR" ] && [ -s "$SHARED_REL_LOG" ]; }; }; }; }; then
  _pkg_rc=0
  if [ -n "$SHARED_REL_READY" ]; then
    _deadline=$(( $(date +%s) + 180 ))
    while [ ! -s "$SHARED_REL_READY" ]; do
      if [ "$(date +%s)" -ge "$_deadline" ]; then
        [ -s "$SHARED_REL_LOG" ] && cat "$SHARED_REL_LOG" >&2 || true
        fail "timed out waiting for shared release sentinel $SHARED_REL_READY"
      fi
      sleep 0.05 2>/dev/null || sleep 1
    done
    _pkg_rc="$(tr -d '[:space:]' < "$SHARED_REL_READY")"
  fi
  case "$_pkg_rc" in 0) ;; *) [ -s "$SHARED_REL_LOG" ] && cat "$SHARED_REL_LOG" >&2 || true; fail "shared package-release.sh failed (exit $_pkg_rc)" ;; esac
  if [ -n "$SHARED_REL_ARCHIVE" ]; then
    ARCHIVE="$SHARED_REL_ARCHIVE"
  else
    for _a in "$SHARED_REL_DIR"/pion-*.tar.gz "$SHARED_REL_DIR"/pion-*.zip; do
      if [ -s "$_a" ]; then
        ARCHIVE="$_a"
        break
      fi
    done
  fi
  [ -s "$ARCHIVE" ] || fail "missing shared release archive (${SHARED_REL_ARCHIVE:-$SHARED_REL_DIR})"
  [ -s "$SHARED_REL_LOG" ] || fail "missing shared release log $SHARED_REL_LOG"
  PKG_LOG="$SHARED_REL_LOG"
  EXPECT_STRIPPED_PAIR="${PION_E2E_RELEASE_STRIPPED_PAIR:-0}"
  echo "(1) reused shared release archive $ARCHIVE"
else
  OUT_DIR="$(dirname -- "$PIONC")"
  if [ ! -s "$OUT_DIR/qbe" ] && [ -s "$ROOT_DIR/out/qbe" ]; then OUT_DIR="$ROOT_DIR/out"; fi
  # The objects scripts/test-linux.sh built once for every suite, if cc and as are still the
  # ones that made them: package those, so (4) compares the very objects the suites link.
  # Otherwise the package compiles its own, as p32a_toolchain's always does.
  STD_C_OBJS=""
  if [ -s "$OUT_DIR/std-c-obj/built-with" ] &&
     { cc --version; as --version; } 2>/dev/null | cmp -s - "$OUT_DIR/std-c-obj/built-with"; then
    STD_C_OBJS="$(ls -d "$OUT_DIR"/std-c-obj/*/)"
  fi
  PKG_PIONC="$PIONC"
  PKG_UNSTRIPPED_PIONC=""
  if [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "x86_64" ] && command -v strip >/dev/null 2>&1 &&
     LC_ALL=C readelf -sW "$PIONC" 2>/dev/null | grep -q "Symbol table '\.symtab'"; then
    # Exercise the release path where bin/pionc is stripped and paired with its unstripped copy.
    PKG_PIONC="$TMP_DIR/pionc_stripped"
    cp "$PIONC" "$PKG_PIONC"
    strip "$PKG_PIONC"
    PKG_UNSTRIPPED_PIONC="$PIONC"
    EXPECT_STRIPPED_PAIR=1
  fi
  PIONC="$PKG_PIONC" PION_UNSTRIPPED_PIONC="$PKG_UNSTRIPPED_PIONC" PION_QBE="$OUT_DIR/qbe" PION_RT_LIB="$OUT_DIR/libpionrt.a" PION_STD_C_OBJS="${STD_C_OBJS%/}" \
    PION_RT_SIMD_LIB="$OUT_DIR/libpionrt_simd.a" PION_RT_PROF_LIB="$OUT_DIR/libpionrt_prof.a" \
    sh "$ROOT_DIR/scripts/package-release.sh" "$TMP_DIR/dist" > "$PKG_LOG" 2>&1 || {
      cat "$PKG_LOG" >&2
      fail "package-release.sh failed"
    }
  ARCHIVE="$(ls "$TMP_DIR/dist"/pion-*.tar.gz "$TMP_DIR/dist"/pion-*.zip 2>/dev/null | head -n 1)"
fi
[ -s "$ARCHIVE" ] || fail "missing packaged archive"
mkdir -p "$TMP_DIR/unpack"
case "$ARCHIVE" in
  *.zip) python3 -S -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$ARCHIVE" "$TMP_DIR/unpack" ;;
  *) tar -xzf "$ARCHIVE" -C "$TMP_DIR/unpack" ;;
esac
TC="$(ls -d "$TMP_DIR/unpack"/pion-* | head -n 1)"
[ -x "$TC/bin/pionc" ] || fail "missing packaged pionc in $TC"
if [ "$EXPECT_STRIPPED_PAIR" -eq 1 ]; then
  grep -q 'baseline x86-64 OK' "$PKG_LOG" || {
    cat "$PKG_LOG" >&2
    fail "package-release.sh did not record baseline x86-64 OK for stripped pionc pair"
  }
  if LC_ALL=C readelf -sW "$TC/bin/pionc" 2>/dev/null | grep -q "Symbol table '\.symtab'"; then
    fail "expected packaged $TC/bin/pionc to be stripped"
  fi
fi
HOST="$("$TC/bin/pionc" --version | sed -n 's/^pionc [^(]*(\([a-z0-9_]*\),.*/\1/p' | head -n 1)"
OBJ_DIR="$TC/lib/std-c-obj/$HOST"
[ -s "$OBJ_DIR/manifest.tsv" ] || fail "missing $OBJ_DIR/manifest.tsv"
echo "(1) packaged and unpacked $HOST prebuilt std C objects -> OK"

# Hardlink / CoW tree copy helper (fallback to plain cp -R).
cp_tree() {
  _src="${1%/.}"; _dst="${2%/}"
  rm -rf "$_dst"
  if cp -al "$_src" "$_dst" 2>/dev/null; then
    return 0
  fi
  rm -rf "$_dst"
  if cp -cR "$_src" "$_dst" 2>/dev/null; then
    return 0
  fi
  cp -R "$_src" "$_dst"
}

# Fake cc wrapper that logs every `-c` invocation for std C sources.
CC_LOG="$TMP_DIR/cc.log"
mkdir -p "$TMP_DIR/bin"
REAL_CC="$(command -v cc)"
cat > "$TMP_DIR/bin/cc" <<EOF
#!/bin/sh
echo "\$*" >> "\${CC_LOG:-$CC_LOG}"
case " \$* " in *" -c "*) [ -z "\${LAST_C_OPT:-}" ] || set -- "\$@" "\$LAST_C_OPT" ;; esac
"$REAL_CC" "\$@"
rc=\$?
if [ "\$rc" -eq 0 ] && [ -n "\${BYTE_OUT_DIR:-}" ]; then
  src=""
  out=""
  prev=""
  for a in "\$@"; do
    [ "\$prev" = "-c" ] && src="\$a"
    [ "\$prev" = "-o" ] && out="\$a"
    prev="\$a"
  done
  case "\$src" in
    */std/*/csrc/*.c)
      pkg=\$(printf '%s' "\$src" | sed -n 's|.*/std/\([^/]*\)/csrc/.*|\1|p')
      stem=\$(basename "\$src" .c)
      [ -n "\$pkg" ] && [ -f "\$out" ] && cp "\$out" "\$BYTE_OUT_DIR/\${pkg}_\${stem}.o"
      ;;
  esac
fi
exit "\$rc"
EOF
chmod +x "$TMP_DIR/bin/cc"
# Also provide a separate custom CC path outside default name check.
cp "$TMP_DIR/bin/cc" "$TMP_DIR/bin/mycc"

APP="$TMP_DIR/app"
mkdir -p "$APP/src"
wf > "$APP/pion.toml" <<'EOF'
[package]
name = "pbapp"
version = "0.1.0"

[dependencies]
fs = { std = true }
EOF
wf > "$APP/src/main.pion" <<'EOF'
import "fs"
fn main(world : World) -> Unit {
  match fs::open_dir(world, ".") {
    Ok(d) => { let _ = fs::dir_close(world, d); io_println(world, "ok") }
    Err(_) => io_println(world, "no")
  }
}
EOF

# run_case <tag> <want: PREBUILT|MISS> <extra env assignments...>
run_case() {
  _tag="$1"
  _want="$2"
  _app="${3:-$APP}"
  shift 3
  _cas="$TMP_DIR/cas_$_tag"
  _cc_log="$TMP_DIR/cc_$_tag.log"
  # The first case has an empty cache; the others start from what it left, the Pion
  # packages and an executable with the prebuilt object, neither of which may be used
  # in place of the C compile each of them expects.
  if [ "$_tag" = clean ]; then
    mkdir -p "$_cas"
  else
    cp_tree "$TMP_DIR/cas_clean" "$_cas"
  fi
  : > "$_cc_log"
  (
    unset CC PION_CC PION_ZIG CFLAGS CPATH C_INCLUDE_PATH OBJC_INCLUDE_PATH \
      INCLUDE EXTERNAL_INCLUDE COMPILER_PATH SDKROOT GCC_EXEC_PREFIX \
      CCC_OVERRIDE_OPTIONS CL _CL_ MACOSX_DEPLOYMENT_TARGET PION_CSTUB_HASH_SYS_HDRS \
      PION_NO_PREBUILT_STD_C PION_QBE PION_RT_LIB \
      PION_RT_SIMD_LIB PION_RT_PROF_LIB PION_SRC PION_STD_DIR PION_TARGET || true
    export PION_CACHE_DIR="$_cas"
    export PION_CAS_TRACE=1
    export CC_LOG="$_cc_log"
    export PATH="$TMP_DIR/bin:$PATH"
    # Whether pionc compiles is decided before the wrapper runs, and no case looks at
    # the machine code: skip the optimizer, most of the cost of the fallback compiles.
    # (4) compares objects byte for byte and does not come through here.
    export LAST_C_OPT=-O0
    for _kv in "$@"; do export "$_kv"; done
    "$TC/bin/pionc" build ${BUILD_FLAGS:-} -o "$TMP_DIR/out_$_tag" "$_app"
  ) > "$TMP_DIR/$_tag.out" 2> "$TMP_DIR/$_tag.trace" || {
    cat "$TMP_DIR/$_tag.out" "$TMP_DIR/$_tag.trace" >&2
    fail "$_tag: build failed"
  }
  got="$("$TMP_DIR/out_$_tag")"
  [ "$got" = "ok" ] || fail "$_tag: expected 'ok', got '$got'"
  if [ "$_want" = "PREBUILT" ]; then
    grep -q 'fs_posix\.c PREBUILT key=' "$TMP_DIR/$_tag.trace" || {
      cat "$TMP_DIR/$_tag.trace" >&2
      fail "$_tag: expected PREBUILT for fs_posix.c"
    }
    if grep -q 'fs_posix\.c MISS ' "$TMP_DIR/$_tag.trace"; then
      cat "$TMP_DIR/$_tag.trace" >&2
      fail "$_tag: unexpected MISS for fs_posix.c"
    fi
    if grep -q ' -c .*fs_posix\.c' "$_cc_log"; then
      cat "$_cc_log" >&2
      fail "$_tag: cc -c was called on fs_posix.c"
    fi
  else
    grep -q 'fs_posix\.c MISS ' "$TMP_DIR/$_tag.trace" || {
      cat "$TMP_DIR/$_tag.trace" >&2
      fail "$_tag: expected fallback MISS for fs_posix.c"
    }
    if grep -q 'fs_posix\.c PREBUILT ' "$TMP_DIR/$_tag.trace"; then
      cat "$TMP_DIR/$_tag.trace" >&2
      fail "$_tag: unexpected PREBUILT hit"
    fi
    grep -q ' -c .*fs_posix\.c' "$_cc_log" || {
      cat "$_cc_log" >&2
      fail "$_tag: expected cc -c invocation on fallback"
    }
  fi
}

# Start independent sections (4, 5, and Linux readelf/cdylib) alongside 2-3.
S4_PID=""
S5_PID=""
S6_PID=""
(
# 4. Byte-identical parity: all 10 production std C `.o` files built live via
# PION_NO_PREBUILT_STD_C=1 (ordinary executable build, matching
# scripts/build-std-c-objs.sh) must match lib/std-c-obj/$HOST/*.o byte-for-byte.
ALL10="$TMP_DIR/all10"
mkdir -p "$ALL10/src" "$TMP_DIR/byte_out" "$TMP_DIR/cas_all10"
wf > "$ALL10/pion.toml" <<'EOF'
[package]
name = "all10pb"
version = "0.1.0"

[dependencies]
dial = { std = true }
fetch = { std = true }
fs = { std = true }
os = { std = true }
proc = { std = true }
rand = { std = true }
term = { std = true }
thread = { std = true }
tls = { std = true }
udp = { std = true }
EOF
wf > "$ALL10/src/main.pion" <<'EOF'
import "dial"
import "fetch"
import "fs"
import "os"
import "proc"
import "rand"
import "term"
import "thread"
import "tls"
import "udp"

fn main(world : World) -> Unit {
  let _ = dial::local_listen
  let _ = fetch::abort_new()
  let _ = match fs::open_dir(world, ".") { Ok(d) => { let _ = fs::dir_close(world, d); 1 } Err(_) => 0 }
  let _ = os::getuid(world)
  let _ = proc::spawn_options()
  let _ = rand::random_hex(world, 4)
  let _ = term::is_windows()
  match thread::start(fn() { () }) { Ok(t) => t.join(), Err(_) => () }
  let _ = tls::tls_config_default()
  let _ = udp::UdpSocket::bind
}
EOF
(
  unset CC PION_CC PION_ZIG CFLAGS CPATH C_INCLUDE_PATH OBJC_INCLUDE_PATH \
    INCLUDE EXTERNAL_INCLUDE COMPILER_PATH SDKROOT GCC_EXEC_PREFIX \
    CCC_OVERRIDE_OPTIONS CL _CL_ MACOSX_DEPLOYMENT_TARGET PION_QBE PION_RT_LIB \
    PION_RT_SIMD_LIB PION_RT_PROF_LIB PION_SRC PION_STD_DIR PION_TARGET \
    PION_CSTUB_HASH_SYS_HDRS || true
  # macOS: compile for the version the bundle was built for, not the host's.
  _minos="$(sed -n 's/.*macos_minos=//p' "$OBJ_DIR/manifest.tsv")"
  if [ -n "$_minos" ]; then export MACOSX_DEPLOYMENT_TARGET="$_minos"; fi
  export PION_CACHE_DIR="$TMP_DIR/cas_all10"
  export PION_NO_PREBUILT_STD_C=1
  export BYTE_OUT_DIR="$TMP_DIR/byte_out"
  export PATH="$TMP_DIR/bin:$PATH"
  "$TC/bin/pionc" build --release -o "$TMP_DIR/out_all10" "$ALL10"
) > "$TMP_DIR/all10.out" 2> "$TMP_DIR/all10.err" || {
  cat "$TMP_DIR/all10.out" "$TMP_DIR/all10.err" >&2
  fail "all10 live build failed"
}
n_cmp=0
for obj_name in $(awk -F '\t' 'NR > 2 && NF == 5 { print $4 }' "$OBJ_DIR/manifest.tsv"); do
  [ -s "$TMP_DIR/byte_out/$obj_name" ] || fail "missing live-compiled $obj_name"
  cmp "$OBJ_DIR/$obj_name" "$TMP_DIR/byte_out/$obj_name" || fail "byte mismatch for $obj_name vs live cc"
  n_cmp=$((n_cmp + 1))
done
[ "$n_cmp" -eq 10 ] || fail "expected 10 byte-identical std C objects, checked $n_cmp"
echo "(4) all $n_cmp/$n_cmp prebuilt std C objects are byte-identical to live cc -> OK"

) > "$TMP_DIR/s4.log" 2>&1 &
S4_PID="$!"
(
# 5. Simulated Windows ARM64 host whose default clang targets MSVC vs MinGW.
MT="$TMP_DIR/win_msvc_repro"
mkdir -p "$MT/bin" "$MT/app/src"
cp_tree "$TC" "$MT/tc"
mkdir -p "$MT/tc/lib/std-c-obj/arm64_win"
python3 -S - "$MT/tc" <<'PY'
import hashlib, os, sys
tc = sys.argv[1]
std = tc + "/share/pion/std"
out = tc + "/lib/std-c-obj/arm64_win"
sha = lambda p: hashlib.sha256(open(p, "rb").read()).hexdigest()
open(out + "/fs_fs_win.o", "wb").write(b"stand-in for the MinGW object")
src = {"std/fs/csrc/fs_win.c": std + "/fs/csrc/fs_win.c", "runtime/pion_rt.h": tc + "/share/pion/runtime/pion_rt.h"}
for pkg in ("fs", "ioerr"):
    for n in os.listdir(f"{std}/{pkg}/csrc"):
        if n.endswith(".h"):
            src[f"std/{pkg}/csrc/{n}"] = f"{std}/{pkg}/csrc/{n}"
key = hashlib.sha256(b"".join(k.encode() + b"\0" + sha(p).encode() + b"\n" for k, p in sorted(src.items()))).hexdigest()
open(out + "/manifest.tsv", "w").write(
    "v1\ntarget=arm64_win\tabi=mingw\tmacos_minos=\n"
    f"std/fs/csrc/fs_win.c\t-I../ioerr/csrc\t{key}\tfs_fs_win.o\t{sha(out + '/fs_fs_win.o')}\n"
)
PY
cat > "$MT/bin/clang" <<'SH'
#!/bin/sh
prev=""
for a in "$@"; do
  [ "$a" = "-dumpmachine" ] && { echo "$TRIPLE"; exit 0; }
  [ "$prev" = "-o" ] && echo stub > "$a"
  prev="$a"
done
echo "clang version 19.1.7"
echo "Target: $TRIPLE"
SH
chmod +x "$MT/bin/clang"
wf > "$MT/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
fs = { std = true }
EOF
cp "$APP/src/main.pion" "$MT/app/src/main.pion"
for spec in "aarch64-w64-windows-gnu:PREBUILT" "aarch64-pc-windows-msvc:MISS"; do
  triple="${spec%%:*}"
  want="${spec#*:}"
  env -u CC -u PION_CC -u PION_ZIG -u PION_WIN_ABI -u PION_RT_LIB \
    PATH="$MT/bin:$PATH" TRIPLE="$triple" OS=Windows_NT PROCESSOR_ARCHITECTURE=ARM64 \
    PION_CACHE_DIR="$MT/cas-$triple" PION_CAS_TRACE=1 \
    "$MT/tc/bin/pionc" build --target arm64_win -o "$MT/app.exe" "$MT/app" > "$MT/log-$triple" 2>&1 || true
  got="$(grep -oE 'fs_win\.c (PREBUILT|MISS)' "$MT/log-$triple" | head -n 1 || true)"
  [ "$got" = "fs_win.c $want" ] || {
    tail -n 20 "$MT/log-$triple" >&2
    fail "win_arm64 $triple: expected 'fs_win.c $want', got '${got:-none}'"
  }
done
echo "(5) simulated arm64_win clang ABI guard (gnu -> PREBUILT, msvc -> MISS) -> OK"

) > "$TMP_DIR/s5.log" 2>&1 &
S5_PID="$!"
PRE_BG_PIDS="$S4_PID $S5_PID"
if [ "$(uname -s)" = "Linux" ]; then
  (
  for obj in "$OBJ_DIR"/*.o; do
    if readelf -sW "$obj" | grep -qE 'UND[[:space:]]+__tls_get_addr([[:space:]]|$)'; then
      readelf -sW "$obj" | grep '__tls_get_addr' >&2 || true
      fail "prebuilt object $obj references __tls_get_addr"
    fi
    if [ "$HOST" = "amd64_sysv" ] && readelf -rW "$obj" | grep -qE 'R_X86_64_TLS(LD|GD)|__tls_get_addr'; then
      readelf -rW "$obj" | grep -E 'R_X86_64_TLS(LD|GD)|__tls_get_addr' >&2 || true
      fail "prebuilt object $obj has TLSLD/TLSGD relocation or __tls_get_addr"
    fi
  done
  FS_CDYLIB="$TMP_DIR/fs_cdylib"
  mkdir -p "$FS_CDYLIB/src" "$TMP_DIR/cas_cdylib"
  wf > "$FS_CDYLIB/pion.toml" <<'EOF'
[package]
name = "fscdylib"
version = "0.1.0"

[dependencies]
fs = { std = true }
EOF
  wf > "$FS_CDYLIB/src/lib.pion" <<'EOF'
import "fs"
pub fn probe(world : World) -> Int {
  match fs::open_dir(world, ".") {
    Ok(d) => { let _ = fs::dir_close(world, d); 1 }
    Err(_) => 0
  }
}
EOF
  : > "$TMP_DIR/cc_cdylib.log"
  (
    unset CC PION_CC PION_ZIG CFLAGS CPATH C_INCLUDE_PATH OBJC_INCLUDE_PATH \
      INCLUDE EXTERNAL_INCLUDE COMPILER_PATH SDKROOT GCC_EXEC_PREFIX \
      CCC_OVERRIDE_OPTIONS CL _CL_ MACOSX_DEPLOYMENT_TARGET PION_CSTUB_HASH_SYS_HDRS \
      PION_NO_PREBUILT_STD_C PION_QBE PION_RT_LIB \
      PION_RT_SIMD_LIB PION_RT_PROF_LIB PION_SRC PION_STD_DIR PION_TARGET || true
    export PION_CACHE_DIR="$TMP_DIR/cas_cdylib"
    export PION_CAS_TRACE=1
    export CC_LOG="$TMP_DIR/cc_cdylib.log"
    export PATH="$TMP_DIR/bin:$PATH"
    "$TC/bin/pionc" build --release --emit-cdylib "$TMP_DIR/libfscd.so" "$FS_CDYLIB"
  ) > "$TMP_DIR/cdylib.out" 2> "$TMP_DIR/cdylib.trace" || {
    cat "$TMP_DIR/cdylib.out" "$TMP_DIR/cdylib.trace" >&2
    fail "cdylib build failed"
  }
  [ -s "$TMP_DIR/libfscd.so" ] || fail "missing $TMP_DIR/libfscd.so"
  grep -q 'fs_posix\.c MISS ' "$TMP_DIR/cdylib.trace" || {
    cat "$TMP_DIR/cdylib.trace" >&2
    fail "cdylib: expected MISS for fs_posix.c on Linux"
  }
  if grep -q 'fs_posix\.c PREBUILT ' "$TMP_DIR/cdylib.trace"; then
    cat "$TMP_DIR/cdylib.trace" >&2
    fail "cdylib: unexpected PREBUILT hit on Linux"
  fi
  grep -qE -- '(^| )-fPIC( |.*)-c .*fs_posix\.c' "$TMP_DIR/cc_cdylib.log" || {
    cat "$TMP_DIR/cc_cdylib.log" >&2
    fail "cdylib: expected cc -fPIC -c for fs_posix.c"
  }
  ) > "$TMP_DIR/s6.log" 2>&1 &
  S6_PID="$!"
  PRE_BG_PIDS="$PRE_BG_PIDS $S6_PID"
fi

# 2. Clean empty-cache hit (0 cc -c calls).
run_case clean PREBUILT "$APP"
echo "(2) clean empty-cache hit: PREBUILT, 0 cc -c on fs_posix.c -> OK"

# 3a..3d: independent read-only fallback cases (bounded 4 workers).
APP_DEP="$TMP_DIR/app_dep"
mkdir -p "$APP_DEP/src"
wf > "$APP_DEP/pion.toml" <<'EOF'
[package]
name = "pbappdep"
version = "0.1.0"

[dependencies]
fs = { std = true }

[link.dep.fs]
cc_flags = ["-DPION_TEST_OVERRIDE=1"]
EOF
cp "$APP/src/main.pion" "$APP_DEP/src/main.pion"

# Copy std tree via hardlinks and replace only the edited file (never mutate $TC).
replace_append() {
  _file="$1"; _extra="$2"
  { cat "$_file"; printf '%s' "$_extra"; } > "$_file.new"
  mv -f "$_file.new" "$_file"
}

STD_MOD="$TMP_DIR/std_mod"
cp_tree "$TC/share/pion/std" "$STD_MOD"
replace_append "$STD_MOD/fs/csrc/fs_posix.c" '
/* edit */
'

STD_MODPKGH="$TMP_DIR/std_modpkgh"
cp_tree "$TC/share/pion/std" "$STD_MODPKGH"
replace_append "$STD_MODPKGH/fs/csrc/fs_list.h" '
/* pkg hdr edit */
'

STD_MODH="$TMP_DIR/std_modh"
cp_tree "$TC/share/pion/std" "$STD_MODH"
replace_append "$STD_MODH/ioerr/csrc/pion_ioerr.h" '
/* hdr edit */
'

STD_MODF="$TMP_DIR/std_modf"
cp_tree "$TC/share/pion/std" "$STD_MODF"
sed 's|cc_flags = \["-I../ioerr/csrc"\]|cc_flags = ["-I../ioerr/csrc", "-DPION_STD_FLAG=1"]|' \
  "$STD_MODF/fs/pion.toml" > "$STD_MODF/fs/pion.toml.new"
mv -f "$STD_MODF/fs/pion.toml.new" "$STD_MODF/fs/pion.toml"

STD_SUBD="$TMP_DIR/std_subd"
cp_tree "$TC/share/pion/std" "$STD_SUBD"
mkdir -p "$STD_SUBD/fs/csrc/sub"

# Run the 13 fallback cases + corrupt (on an unlinked copy of $TC) + Linux rel_fs
# across 3 balanced worker lanes with exact-PID waits (no 4-batch straggler barrier).
case_depflag() {
  run_case depflag MISS "$APP_DEP"
  if grep -q -- '-DPION_PROF' "$TMP_DIR/cc_depflag.log"; then fail "depflag: a plain build got the flags of --profile"; fi
}
case_profile() {
  run_case profile MISS "$APP" "BUILD_FLAGS=--profile"
  grep -q -- ' -fno-omit-frame-pointer .*-DPION_PROF=1 .*-c .*fs_posix\.c' "$TMP_DIR/cc_profile.log" || {
    cat "$TMP_DIR/cc_profile.log" >&2
    fail "profile: fs_posix.c was compiled without the flags of --profile"
  }
}
case_corrupt() {
  # Hardlinked tree copy: unlink+replace the object (never append in-place).
  cp_tree "$TC" "$TMP_DIR/tc_corrupt"
  _cobj="$TMP_DIR/tc_corrupt/lib/std-c-obj/$HOST/fs_fs_posix.o"
  { cat "$_cobj"; printf 'corrupt'; } > "$_cobj.new"
  mv -f "$_cobj.new" "$_cobj"
  (
    TC="$TMP_DIR/tc_corrupt"
    run_case corrupt MISS "$APP"
  )
}
case_rel_fs() {
  [ "$(uname -s)" = "Linux" ] || return 0
  run_case rel_fs PREBUILT "$APP" "BUILD_FLAGS=--release"
  if [ "$HOST" = "amd64_sysv" ]; then
    if readelf -dW "$TMP_DIR/out_rel_fs" | grep -q 'ld-linux-x86-64\.so\.2'; then
      readelf -dW "$TMP_DIR/out_rel_fs" | grep NEEDED >&2 || true
      fail "rel_fs executable unexpectedly has DT_NEEDED ld-linux-x86-64.so.2"
    fi
    "$TC/bin/pionc" diag deps --allow libc.so.6,libm.so.6,libpthread.so.0,libdl.so.2 "$TMP_DIR/out_rel_fs" > "$TMP_DIR/diag_deps.out" 2>&1 || {
      cat "$TMP_DIR/diag_deps.out" >&2
      fail "pionc diag deps rejected rel_fs executable"
    }
  fi
}

(
  run_case noenv MISS "$APP" "PION_NO_PREBUILT_STD_C=1"
  run_case cc MISS "$APP" "CC=$TMP_DIR/bin/mycc"
  run_case cflags MISS "$APP" "CFLAGS=-O2"
  run_case cpath MISS "$APP" "CPATH=$TMP_DIR"
  run_case cinc MISS "$APP" "C_INCLUDE_PATH=$TMP_DIR"
) > "$TMP_DIR/fb1.log" 2>&1 &
FB1_PID="$!"
(
  case_depflag
  case_profile
  run_case modc MISS "$APP" "PION_STD_DIR=$STD_MOD"
  run_case modpkgh MISS "$APP" "PION_STD_DIR=$STD_MODPKGH"
  run_case modh MISS "$APP" "PION_STD_DIR=$STD_MODH"
) > "$TMP_DIR/fb2.log" 2>&1 &
FB2_PID="$!"
(
  run_case modf MISS "$APP" "PION_STD_DIR=$STD_MODF"
  run_case hashsys MISS "$APP" "PION_CSTUB_HASH_SYS_HDRS=1"
  run_case subdh MISS "$APP" "PION_STD_DIR=$STD_SUBD"
  case_corrupt
  case_rel_fs
) > "$TMP_DIR/fb3.log" 2>&1 &
FB3_PID="$!"
PRE_BG_PIDS="$S4_PID $S5_PID ${S6_PID:+$S6_PID }$FB1_PID $FB2_PID $FB3_PID"

_fb_rc=0
wait "$FB1_PID" || _fb_rc=$?
wait "$FB2_PID" || _fb_rc=$?
wait "$FB3_PID" || _fb_rc=$?
cat "$TMP_DIR/fb1.log" "$TMP_DIR/fb2.log" "$TMP_DIR/fb3.log"
[ "$_fb_rc" -eq 0 ] || fail "one or more fallback cases failed"
echo "(3) all fallback guards (env/CC/CFLAGS/CPATH/C_INCLUDE_PATH/hash_sys/dep.fs/--profile/mod .c/pkg .h/ioerr .h/cc_flags/csrc subdir/corrupt .o) -> OK"

_s4_rc=0
wait "$S4_PID" || _s4_rc=$?
S4_PID=""
cat "$TMP_DIR/s4.log"
[ "$_s4_rc" -eq 0 ] || fail "all10 live parity failed (exit $_s4_rc)"

_s5_rc=0
wait "$S5_PID" || _s5_rc=$?
S5_PID=""
cat "$TMP_DIR/s5.log"
[ "$_s5_rc" -eq 0 ] || fail "arm64_win clang ABI guard failed (exit $_s5_rc)"

if [ "$(uname -s)" = "Linux" ]; then
  _s6_rc=0
  wait "$S6_PID" || _s6_rc=$?
  S6_PID=""
  cat "$TMP_DIR/s6.log"
  [ "$_s6_rc" -eq 0 ] || fail "Linux TLS/NEEDED/cdylib check failed (exit $_s6_rc)"
  echo "(6) Linux TLS/NEEDED hygiene & --emit-cdylib -fPIC fallback -> OK"
fi
PRE_BG_PIDS=""

echo "PASS (prebuilt_std_c_obj)"
