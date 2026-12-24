#!/bin/sh
# E2E: `[link.test]` and `[link.test.<os>]` package-local test-only native link sections in `pion.toml`.
# Verifies:
#   1. `pionc build` ignores `[link.test]` / `[link.test.<os>]` completely (including missing test c_sources).
#   2. `pionc test` on a library wrapper (`lib_wrap`) shares production `[link] c_sources` CAS (HIT!)
#      while compiling & linking its own `[link.test]` + `[link.test.<os>]` `c_sources` / `cc_flags`.
#   3. `pionc test` on a downstream host (`host`) that defines the real native symbol in `[link]` does NOT
#      inherit `lib_wrap`'s `[link.test]` (no duplicate-symbol collision!), while still linking `host`'s own
#      `[link.test]` `c_sources` + `search_paths` / `libs` (and ignores broken `[link.test]` in unselected deps).
#   4. Editing ONLY a `[link.test]` C source (without touching any `.pion` file) invalidates `testmeta`/`testbin` CAS.
#   5. Unknown `[link.test.<bad>]` / `[link.tests]` section headers are rejected by `pionc check` with line numbers.
set -eu
# Exercise object-only link reuse across changes to the raw package tree.
export PION_NO_PROVENANCE=1

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*|[A-Za-z]:/*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export PION_CACHE_DIR="$TMP/cas"

# Every external command costs a fork plus an exec under MSYS2 (two Windows
# processes, tens of ms each on a loaded runner). The helpers below do in the
# shell what gives the same answer there.
#
# put <file>: `cat > file` for a here-document, in the shell.
put() {
  while IFS= read -r _l; do printf '%s\n' "$_l"; done > "$1"
}
# emit: `cat` of a here-document to stdout, in the shell.
emit() {
  while IFS= read -r _l; do printf '%s\n' "$_l"; done
}
CR=$(printf '\r')
NL='
'
# nocr <text>: sets NOCR to what `printf '%s' text | tr -d '\r'` inside `$(...)`
# gives (every CR removed, then trailing newlines dropped).
nocr() {
  NOCR=$1
  while :; do
    case $NOCR in
      *"$CR"*) NOCR=${NOCR%%"$CR"*}${NOCR#*"$CR"} ;;
      *) break ;;
    esac
  done
  while :; do
    case $NOCR in
      *"$NL") NOCR=${NOCR%"$NL"} ;;
      *) break ;;
    esac
  done
}
# run_out <cmd...>: runs a built program, sets OUT to its stdout as
# `$(cmd | tr -d '\r')` gave (its exit status ignored, as in that pipeline).
run_out() {
  OUT=$("$@") || :
  nocr "$OUT"
  OUT=$NOCR
}
# run_log <cmd...>: runs cmd with stdout and stderr in LOG (what `cmd > log 2>&1`
# wrote, less trailing newlines), returning its status. run_log_trace: the same
# with PION_CAS_TRACE=1 for that command only.
run_log() {
  _rc=0
  LOG=$("$@" 2>&1) || _rc=$?
  return "$_rc"
}
run_log_trace() {
  _rc=0
  LOG=$(PION_CAS_TRACE=1 "$@" 2>&1) || _rc=$?
  return "$_rc"
}
# has <text> <literal>: `grep -q literal` on text for a pattern without BRE
# metacharacters that spans no line, in the shell.
has() {
  case $1 in *"$2"*) return 0 ;; *) return 1 ;; esac
}
# fail_log <message>: the message, then LOG (as `cat log >&2`), and exit 1.
fail_log() {
  echo "$1" >&2
  printf '%s\n' "$LOG" >&2
  exit 1
}

# The active target (`pionc --version`: "pionc <version> (<target>, ...)"), read
# once here so one mkdir makes every package directory of the script.
VER=$("$PIONC" --version)
nocr "$VER"
VER=$NOCR
ACTIVE_T=$VER
case $VER in
  "pionc "*" ("*","*)
    ACTIVE_T=${VER#pionc * (}
    ACTIVE_T=${ACTIVE_T%%,*}
    ;;
esac

WS="$TMP/ws"
TPKG="$WS/target_pkg"
TDEP="$WS/target_dep"
TAPP="$WS/target_app"
mkdir -p "$PION_CACHE_DIR" "$WS/lib_wrap/src" "$WS/lib_wrap/csrc" "$WS/host/src" "$WS/host/csrc" \
  "$WS/bad_sec/src" "$TPKG/src" "$TPKG/csrc" "$TPKG/vendor/$ACTIVE_T" "$TDEP/src" "$TDEP/csrc" "$TAPP/src"

put "$WS/lib_wrap/pion.toml" <<'EOF'
[package]
name = "lib_wrap"
version = "0.1.0"

[link]
c_sources = ["csrc/prod.c"]
cc_flags = ["-DPROD_BASE=10"]

[link.test]
c_sources = ["csrc/test_shim.c"]
cc_flags = ["-DTEST_BONUS=5"]

[link.test.linux]
cc_flags = ["-DTEST_OS_BONUS=2"]

[link.test.macos]
cc_flags = ["-DTEST_OS_BONUS=2"]

[link.test.windows]
cc_flags = ["-DTEST_OS_BONUS=2"]
EOF

put "$WS/lib_wrap/csrc/prod.c" <<'EOF'
#include <stdint.h>
int64_t dep_prod_val(void) {
#ifdef TEST_BONUS
  return -999;
#else
  return PROD_BASE;
#endif
}
EOF

put "$WS/lib_wrap/csrc/test_shim.c" <<'EOF'
#include <stdint.h>
int64_t native_answer(void) {
  return PROD_BASE + TEST_BONUS + TEST_OS_BONUS;
}
EOF

put "$WS/lib_wrap/src/lib.pion" <<'EOF'
extern "C" fn dep_prod_val() -> Int = "dep_prod_val"
pub extern "C" fn native_answer() -> Int = "native_answer"

pub fn prod_val() -> Int {
  unsafe { dep_prod_val() }
}
EOF

put "$WS/lib_wrap/src/lib_test.pion" <<'EOF'
test "lib_wrap standalone test uses its own [link.test] shim" {
  if prod_val() != 10 { panic("prod_val mismatch") }
  if (unsafe { native_answer() }) != 17 { panic("native_answer shim mismatch") }
}
EOF

# Optionally build a real static archive `libtestextra.a` to verify `[link.test] search_paths + libs`
# (skipped only on Windows MSVC toolchains lacking POSIX `ar`).
HAS_EXTRA_LIB=0
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
case "$UNAME_S" in
  Linux|Darwin)
    if command -v "${CC:-cc}" >/dev/null 2>&1 && command -v ar >/dev/null 2>&1; then
      put "$WS/host/csrc/extra_lib.c" <<'EOF'
#include <stdint.h>
int64_t extra_lib_val(void) {
  return 77;
}
EOF
      "${CC:-cc}" -c "$WS/host/csrc/extra_lib.c" -o "$WS/host/csrc/extra_lib.o"
      ar rcs "$WS/host/csrc/libtestextra.a" "$WS/host/csrc/extra_lib.o"
      rm -f "$WS/host/csrc/extra_lib.o"
      HAS_EXTRA_LIB=1
    fi
    ;;
esac

if [ "$HAS_EXTRA_LIB" -eq 1 ]; then
  put "$WS/host/pion.toml" <<'EOF'
[package]
name = "host"
version = "0.1.0"

[dependencies]
lib_wrap = { path = "../lib_wrap" }

[link]
c_sources = ["csrc/real.c"]

[link.test]
c_sources = ["csrc/host_test_helper.c"]
cc_flags = ["-DHOST_TEST_VAL=99"]
search_paths = ["csrc"]
libs = ["testextra"]
EOF
else
  put "$WS/host/pion.toml" <<'EOF'
[package]
name = "host"
version = "0.1.0"

[dependencies]
lib_wrap = { path = "../lib_wrap" }

[link]
c_sources = ["csrc/real.c"]

[link.test]
c_sources = ["csrc/host_test_helper.c"]
cc_flags = ["-DHOST_TEST_VAL=99"]
EOF
fi

put "$WS/host/csrc/real.c" <<'EOF'
#include <stdint.h>
int64_t native_answer(void) {
  return 42;
}
EOF

put "$WS/host/csrc/host_test_helper.c" <<'EOF'
#include <stdint.h>
int64_t host_test_val(void) {
  return HOST_TEST_VAL;
}
EOF

put "$WS/host/src/main.pion" <<'EOF'
import "lib_wrap"

pub fn main(world : World) -> Int {
  io_println(
    world,
    "prod=" + lib_wrap::prod_val().to_string() + " answer=" + unsafe { lib_wrap::native_answer() }.to_string(),
  )
  0
}
EOF

if [ "$HAS_EXTRA_LIB" -eq 1 ]; then
  put "$WS/host/src/host_test.pion" <<'EOF'
import "lib_wrap"

extern "C" fn host_test_val() -> Int = "host_test_val"
extern "C" fn extra_lib_val() -> Int = "extra_lib_val"

test "host test uses real native_answer (no dup symbol) and own [link.test] c_sources + libs" {
  if lib_wrap::prod_val() != 10 { panic("prod_val mismatch") }
  if (unsafe { lib_wrap::native_answer() }) != 42 { panic("expected host real native_answer == 42") }
  if (unsafe { host_test_val() }) != 99 { panic("host_test_val mismatch") }
  if (unsafe { extra_lib_val() }) != 77 { panic("extra_lib_val mismatch") }
}
EOF
else
  put "$WS/host/src/host_test.pion" <<'EOF'
import "lib_wrap"

extern "C" fn host_test_val() -> Int = "host_test_val"

test "host test uses real native_answer (no dup symbol) and own [link.test] c_sources" {
  if lib_wrap::prod_val() != 10 { panic("prod_val mismatch") }
  if (unsafe { lib_wrap::native_answer() }) != 42 { panic("expected host real native_answer == 42") }
  if (unsafe { host_test_val() }) != 99 { panic("host_test_val mismatch") }
}
EOF
fi

# 1. Production build of `host` ignores `[link.test]` in both `lib_wrap` and `host`.
"$PIONC" build --release -o "$TMP/host_bin" "$WS/host"
run_out "$TMP/host_bin"
PROD_OUT=$OUT
if [ "$PROD_OUT" != "prod=10 answer=42" ]; then
  echo "FAIL: expected 'prod=10 answer=42', got '$PROD_OUT'" >&2
  exit 1
fi

# 2. `pionc test --release lib_wrap` links lib_wrap's `[link.test]` + `[link.test.<os>]`.
if ! run_log "$PIONC" test --release "$WS/lib_wrap"; then
  fail_log "FAIL: pionc test --release lib_wrap failed"
fi
has "$LOG" "1 passed; 0 failed" || fail_log "FAIL: expected 1 passed in lib_wrap test"

# 3. `pionc test --release host` shares zero-copy CAS HITs on prod.c and real.c from step 1,
#    links host's real.c (NO duplicate symbol with lib_wrap's test_shim.c!), and links host's own
#    `[link.test]` c_sources + libs.
if ! run_log_trace "$PIONC" test --release "$WS/host"; then
  fail_log "FAIL: pionc test --release host failed (duplicate symbol or missing host [link.test])"
fi
has "$LOG" "prod.c HIT" || fail_log "FAIL: expected zero-copy CAS HIT for dep prod.c during pionc test --release host"
has "$LOG" "real.c HIT" || fail_log "FAIL: expected zero-copy CAS HIT for host real.c during pionc test --release host"
has "$LOG" "1 passed; 0 failed" || fail_log "FAIL: expected 1 passed in host test"

# 4. Isolated C-only edit to `lib_wrap/csrc/test_shim.c` (WITHOUT touching any `.pion` file)
#    must invalidate `testmeta`/`testbin` CAS and cause the existing test assertion to fail.
put "$WS/lib_wrap/csrc/test_shim.c" <<'EOF'
#include <stdint.h>
int64_t native_answer(void) {
  return 100 + PROD_BASE + TEST_BONUS + TEST_OS_BONUS;
}
EOF
if run_log "$PIONC" test --release "$WS/lib_wrap"; then
  fail_log "FAIL: editing only [link.test] test_shim.c must invalidate CAS and fail stale assertion"
fi
put "$WS/lib_wrap/src/lib_test.pion" <<'EOF'
test "lib_wrap standalone test uses its own [link.test] shim" {
  if prod_val() != 10 { panic("prod_val mismatch") }
  if (unsafe { native_answer() }) != 117 { panic("native_answer shim mismatch after edit") }
}
EOF
if ! run_log "$PIONC" test --release "$WS/lib_wrap"; then
  fail_log "FAIL: pionc test --release lib_wrap failed after updating assertion to 117"
fi

# 5. Missing c_source in dep `lib_wrap`'s `[link.test]` must NOT break `pionc build host` OR `pionc test host`.
put "$WS/lib_wrap/pion.toml" <<'EOF'
[package]
name = "lib_wrap"
version = "0.1.0"

[link]
c_sources = ["csrc/prod.c"]
cc_flags = ["-DPROD_BASE=10"]

[link.test]
c_sources = ["csrc/missing_dep_test_only.c"]
EOF
"$PIONC" build --release -o "$TMP/host_bin2" "$WS/host"
if ! run_log "$PIONC" test --release "$WS/host"; then
  fail_log "FAIL: unselected dep's missing [link.test] c_source must not break host test"
fi

# 6. Missing c_source in `host`'s own `[link.test]` does NOT break `pionc build host`, and DOES fail `pionc test host`.
put "$WS/host/pion.toml" <<'EOF'
[package]
name = "host"
version = "0.1.0"

[dependencies]
lib_wrap = { path = "../lib_wrap" }

[link]
c_sources = ["csrc/real.c"]

[link.test]
c_sources = ["csrc/does_not_exist.c"]
EOF
"$PIONC" build --release -o "$TMP/host_bin3" "$WS/host"
run_out "$TMP/host_bin3"
PROD_OUT3=$OUT
if [ "$PROD_OUT3" != "prod=10 answer=42" ]; then
  echo "FAIL: build should ignore missing [link.test] c_source, got '$PROD_OUT3'" >&2
  exit 1
fi
if run_log "$PIONC" test --release "$WS/host"; then
  echo "FAIL: pionc test must fail on missing [link.test] c_source" >&2
  exit 1
fi
has "$LOG" "c_source does not exist" || fail_log "FAIL: expected 'c_source does not exist' diagnostic"

# 7. Unknown `[link.*]` / `[link.test.*]` section names fail `pionc check` with line numbers.
put "$WS/bad_sec/src/main.pion" <<'EOF'
pub fn main() -> Int { 0 }
EOF
for bad in "link.test.freebsd" "link.tests" "link.foo" "link.native" "link.test.native" "link.x86_64"; do
  put "$WS/bad_sec/pion.toml" <<EOF
[package]
name = "bad_sec"
version = "0.1.0"

[$bad]
libs = ["x"]
EOF
  if run_log "$PIONC" check "$WS/bad_sec"; then
    echo "FAIL: pionc check must reject unknown link section [$bad]" >&2
    exit 1
  fi
  has "$LOG" "unknown link section" || fail_log "FAIL: expected 'unknown link section' for [$bad]"
done

# 8. Target-specific `[link.<target>]` and `[link.test.<target>]` selection, merge order
#    (`[link]` -> `[link.<os>]` -> `[link.<target>]` and test counterpart), sibling same-OS target
#    isolation (missing objects/c_sources in inactive sibling target never break build/test),
#    and CAS invalidation/stability.
# ACTIVE_T: read from `pionc --version` at the top of the script.
case "$ACTIVE_T" in
  arm64_apple) ACTIVE_OS="macos";   OTHER_SAME_OS_T="amd64_apple" ;;
  amd64_apple) ACTIVE_OS="macos";   OTHER_SAME_OS_T="arm64_apple" ;;
  amd64_sysv)  ACTIVE_OS="linux";   OTHER_SAME_OS_T="arm64" ;;
  arm64)       ACTIVE_OS="linux";   OTHER_SAME_OS_T="amd64_sysv" ;;
  rv64)        ACTIVE_OS="linux";   OTHER_SAME_OS_T="amd64_sysv" ;;
  amd64_win)   ACTIVE_OS="windows"; OTHER_SAME_OS_T="arm64_win" ;;
  arm64_win)   ACTIVE_OS="windows"; OTHER_SAME_OS_T="amd64_win" ;;
  *)
    echo "FAIL: unexpected pionc host_target '$ACTIVE_T'" >&2
    exit 1
    ;;
esac


put "$TPKG/csrc/base.c" <<'EOF'
#include <stdint.h>
int64_t order_val(void) {
  return ORDER_VAL;
}
int64_t target_cc_val(void) {
  return TARGET_ONLY_VAL;
}
EOF

put "$TPKG/csrc/active_target.c" <<'EOF'
#include <stdint.h>
int64_t active_target_src_val(void) {
  return 30 + ORDER_VAL;
}
EOF

put "$TPKG/csrc/active_test_target.c" <<'EOF'
#include <stdint.h>
int64_t active_test_target_val(void) {
  return ORDER_VAL * 100 + TARGET_ONLY_VAL + TEST_TARGET_VAL;
}
EOF

HAS_TARGET_OBJ=0
ARCH_CC="${CC:-}"
if [ -z "$ARCH_CC" ]; then
  if command -v cc >/dev/null 2>&1; then
    ARCH_CC="cc"
  elif command -v clang >/dev/null 2>&1; then
    ARCH_CC="clang"
  fi
fi
if [ -n "$ARCH_CC" ] && command -v "$ARCH_CC" >/dev/null 2>&1; then
  put "$TPKG/csrc/arch_obj.c" <<'EOF'
#include <stdint.h>
int64_t arch_obj_val(void) {
  return 55;
}
EOF
  put "$TPKG/csrc/test_arch_obj.c" <<'EOF'
#include <stdint.h>
int64_t test_arch_obj_val(void) {
  return 88;
}
EOF
  if "$ARCH_CC" -c "$TPKG/csrc/arch_obj.c" -o "$TPKG/vendor/$ACTIVE_T/arch_obj.o" >/dev/null 2>&1 && \
     "$ARCH_CC" -c "$TPKG/csrc/test_arch_obj.c" -o "$TPKG/vendor/$ACTIVE_T/test_arch_obj.o" >/dev/null 2>&1; then
    HAS_TARGET_OBJ=1
  fi
fi

write_target_manifest() {
  local_tval="$1"
  local_inactive_note="$2"
  {
    emit <<EOF
[package]
name = "target_pkg"
version = "0.1.0"

[link]
c_sources = ["csrc/base.c"]
cc_flags = ["-DORDER_VAL=1"]

[link.$ACTIVE_OS]
cc_flags = ["-UORDER_VAL", "-DORDER_VAL=2"]

[link.$ACTIVE_T]
c_sources = ["csrc/active_target.c"]
cc_flags = ["-UORDER_VAL", "-DORDER_VAL=3", "-DTARGET_ONLY_VAL=$local_tval"]
EOF
    if [ "$HAS_TARGET_OBJ" -eq 1 ]; then
      echo "objects = [\"vendor/$ACTIVE_T/arch_obj.o\"]"
    fi
    emit <<EOF

[link.$OTHER_SAME_OS_T]
objects = ["vendor/$OTHER_SAME_OS_T/$local_inactive_note.lib"]
c_sources = ["csrc/does_not_exist_$OTHER_SAME_OS_T.c"]
cc_flags = ["-DINACTIVE_BROKEN=1"]

[link.test.$ACTIVE_T]
c_sources = ["csrc/active_test_target.c"]
cc_flags = ["-UORDER_VAL", "-DORDER_VAL=4", "-DTEST_TARGET_VAL=11"]
EOF
    if [ "$HAS_TARGET_OBJ" -eq 1 ]; then
      echo "objects = [\"vendor/$ACTIVE_T/test_arch_obj.o\"]"
    fi
    emit <<EOF

[link.test.$OTHER_SAME_OS_T]
objects = ["vendor/$OTHER_SAME_OS_T/missing_test.lib"]
c_sources = ["csrc/does_not_exist_test_$OTHER_SAME_OS_T.c"]
EOF
  } > "$TPKG/pion.toml"
}

write_target_manifest 7 "missing_v1"

if [ "$HAS_TARGET_OBJ" -eq 1 ]; then
  put "$TPKG/src/main.pion" <<'EOF'
extern "C" fn order_val() -> Int = "order_val"
extern "C" fn target_cc_val() -> Int = "target_cc_val"
extern "C" fn active_target_src_val() -> Int = "active_target_src_val"
extern "C" fn arch_obj_val() -> Int = "arch_obj_val"

pub fn main(world : World) -> Int {
  io_println(
    world,
    "o=" + unsafe { order_val() }.to_string() +
    " t=" + unsafe { target_cc_val() }.to_string() +
    " s=" + unsafe { active_target_src_val() }.to_string() +
    " obj=" + unsafe { arch_obj_val() }.to_string(),
  )
  0
}
EOF
  put "$TPKG/src/main_test.pion" <<'EOF'
extern "C" fn active_test_target_val() -> Int = "active_test_target_val"
extern "C" fn test_arch_obj_val() -> Int = "test_arch_obj_val"

test "target-specific [link.<target>] and [link.test.<target>] merge order and objects" {
  if (unsafe { order_val() }) != 3 { panic("prod order_val must stay 3") }
  if (unsafe { target_cc_val() }) != 7 { panic("prod target_cc_val mismatch") }
  if (unsafe { active_target_src_val() }) != 33 { panic("active_target_src_val mismatch") }
  if (unsafe { arch_obj_val() }) != 55 { panic("arch_obj_val mismatch") }
  if (unsafe { active_test_target_val() }) != 418 { panic("active_test_target_val mismatch") }
  if (unsafe { test_arch_obj_val() }) != 88 { panic("test_arch_obj_val mismatch") }
}
EOF
  EXPECT_PROD="o=3 t=7 s=33 obj=55"
  EXPECT_PROD_V2="o=3 t=8 s=33 obj=55"
else
  put "$TPKG/src/main.pion" <<'EOF'
extern "C" fn order_val() -> Int = "order_val"
extern "C" fn target_cc_val() -> Int = "target_cc_val"
extern "C" fn active_target_src_val() -> Int = "active_target_src_val"

pub fn main(world : World) -> Int {
  io_println(
    world,
    "o=" + unsafe { order_val() }.to_string() +
    " t=" + unsafe { target_cc_val() }.to_string() +
    " s=" + unsafe { active_target_src_val() }.to_string(),
  )
  0
}
EOF
  put "$TPKG/src/main_test.pion" <<'EOF'
extern "C" fn active_test_target_val() -> Int = "active_test_target_val"

test "target-specific [link.<target>] and [link.test.<target>] merge order" {
  if (unsafe { order_val() }) != 3 { panic("prod order_val must stay 3") }
  if (unsafe { target_cc_val() }) != 7 { panic("prod target_cc_val mismatch") }
  if (unsafe { active_target_src_val() }) != 33 { panic("active_target_src_val mismatch") }
  if (unsafe { active_test_target_val() }) != 418 { panic("active_test_target_val mismatch") }
}
EOF
  EXPECT_PROD="o=3 t=7 s=33"
  EXPECT_PROD_V2="o=3 t=8 s=33"
fi

# 8a. Build uses [link] -> [link.<os>] -> [link.<target>] and ignores inactive sibling same-OS target.
"$PIONC" build --release -o "$TMP/target_bin1" "$TPKG"
run_out "$TMP/target_bin1"
TOUT1=$OUT
if [ "$TOUT1" != "$EXPECT_PROD" ]; then
  echo "FAIL: [link.$ACTIVE_T] build expected '$EXPECT_PROD', got '$TOUT1'" >&2
  exit 1
fi

# 8b. `pionc test` reuses prod c_sources CAS (HIT!) and appends [link.test.<target>].
if ! run_log_trace "$PIONC" test --release "$TPKG"; then
  fail_log "FAIL: pionc test --release target_pkg failed"
fi
has "$LOG" "base.c HIT" || fail_log "FAIL: expected CAS HIT for base.c during pionc test target_pkg"
has "$LOG" "active_target.c HIT" || fail_log "FAIL: expected CAS HIT for active_target.c during pionc test target_pkg"
has "$LOG" "1 passed; 0 failed" || fail_log "FAIL: expected 1 passed in target_pkg test"

# 8c. Editing ONLY inactive sibling target [link.<OTHER_SAME_OS_T>] preserves 100% unit/cstub CAS HIT
#     (and binary-level CAS HIT whenever the active target has no uncacheable prebuilt objects).
write_target_manifest 7 "missing_v2"
# A failing build stops the script (set -e), as the plain command did.
run_log_trace "$PIONC" build --release -o "$TMP/target_bin_same" "$TPKG"
has "$LOG" "pkg=target_pkg HIT" || fail_log "FAIL: editing inactive [link.$OTHER_SAME_OS_T] must not invalidate pkg=target_pkg CAS"
has "$LOG" "base.c HIT" || fail_log "FAIL: editing inactive [link.$OTHER_SAME_OS_T] must not invalidate base.c CAS"
has "$LOG" "active_target.c HIT" || fail_log "FAIL: editing inactive [link.$OTHER_SAME_OS_T] must not invalidate active_target.c CAS"
if [ "$HAS_TARGET_OBJ" -eq 0 ]; then
  has "$LOG" "[cas] bin=target_pkg HIT" || fail_log "FAIL: editing inactive [link.$OTHER_SAME_OS_T] must preserve binary-level CAS HIT"
fi

# 8d. Editing active [link.<ACTIVE_T>] cc_flags invalidates CAS and updates output.
write_target_manifest 8 "missing_v2"
"$PIONC" build --release -o "$TMP/target_bin2" "$TPKG"
run_out "$TMP/target_bin2"
TOUT2=$OUT
if [ "$TOUT2" != "$EXPECT_PROD_V2" ]; then
  echo "FAIL: after editing [link.$ACTIVE_T], expected '$EXPECT_PROD_V2', got '$TOUT2'" >&2
  exit 1
fi

# 8e. Downstream consumer inherits dep's `[link.<ACTIVE_T>]` (and ignores dep's `[link.<OTHER_SAME_OS_T>]`
#     and dep's `[link.test.<ACTIVE_T>]`).
put "$TDEP/csrc/dep_arch.c" <<'EOF'
#include <stdint.h>
int64_t dep_arch_val(void) { return DEP_ARCH_MACRO; }
EOF
put "$TDEP/pion.toml" <<EOF
[package]
name = "target_dep"
version = "0.1.0"

[link.$ACTIVE_T]
c_sources = ["csrc/dep_arch.c"]
cc_flags = ["-DDEP_ARCH_MACRO=64"]

[link.$OTHER_SAME_OS_T]
objects = ["vendor/$OTHER_SAME_OS_T/missing_dep.lib"]

[link.test.$ACTIVE_T]
c_sources = ["csrc/missing_dep_test_target.c"]
EOF
put "$TDEP/src/lib.pion" <<'EOF'
extern "C" fn dep_arch_val() -> Int = "dep_arch_val"
pub fn get_dep_arch() -> Int { unsafe { dep_arch_val() } }
EOF
put "$TAPP/pion.toml" <<'EOF'
[package]
name = "target_app"
version = "0.1.0"

[dependencies]
target_dep = { path = "../target_dep" }
EOF
put "$TAPP/src/main.pion" <<'EOF'
import "target_dep"
pub fn main(world : World) -> Int {
  io_println(world, "dep=" + target_dep::get_dep_arch().to_string())
  0
}
EOF
put "$TAPP/src/main_test.pion" <<'EOF'
import "target_dep"
test "downstream inherits dep [link.<target>] and ignores dep [link.test.<target>]" {
  if target_dep::get_dep_arch() != 64 { panic("dep_arch_val mismatch") }
}
EOF
"$PIONC" build --release -o "$TMP/target_app_bin" "$TAPP"
run_out "$TMP/target_app_bin"
TAPP_OUT=$OUT
if [ "$TAPP_OUT" != "dep=64" ]; then
  echo "FAIL: downstream target_app build expected 'dep=64', got '$TAPP_OUT'" >&2
  exit 1
fi
# Editing inactive sibling target [link.<OTHER_SAME_OS_T>] (including its `objects`) in dep
# must preserve binary-level CAS HIT for cache-eligible `target_app`.
put "$TDEP/pion.toml" <<EOF
[package]
name = "target_dep"
version = "0.1.0"

[link.$ACTIVE_T]
c_sources = ["csrc/dep_arch.c"]
cc_flags = ["-DDEP_ARCH_MACRO=64"]

[link.$OTHER_SAME_OS_T]
objects = ["vendor/$OTHER_SAME_OS_T/missing_dep_v2.lib"]

[link.test.$ACTIVE_T]
c_sources = ["csrc/missing_dep_test_target.c"]
EOF
run_log_trace "$PIONC" build --release -o "$TMP/target_app_bin_same" "$TAPP"
has "$LOG" "[cas] bin=target_app HIT" || fail_log "FAIL: editing inactive dep [link.$OTHER_SAME_OS_T] objects must preserve binary-level CAS HIT"
if ! run_log "$PIONC" test --release "$TAPP"; then
  fail_log "FAIL: downstream target_app test failed"
fi
has "$LOG" "1 passed; 0 failed" || fail_log "FAIL: expected 1 passed in target_app test"

echo "p_link_test_section: PASS"
