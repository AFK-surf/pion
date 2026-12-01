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

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*|[A-Za-z]:/*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export PION_CACHE_DIR="$TMP/cas"
mkdir -p "$PION_CACHE_DIR"

WS="$TMP/ws"
mkdir -p "$WS/lib_wrap/src" "$WS/lib_wrap/csrc" "$WS/host/src" "$WS/host/csrc"

cat > "$WS/lib_wrap/pion.toml" <<'EOF'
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

cat > "$WS/lib_wrap/csrc/prod.c" <<'EOF'
#include <stdint.h>
int64_t dep_prod_val(void) {
#ifdef TEST_BONUS
  return -999;
#else
  return PROD_BASE;
#endif
}
EOF

cat > "$WS/lib_wrap/csrc/test_shim.c" <<'EOF'
#include <stdint.h>
int64_t native_answer(void) {
  return PROD_BASE + TEST_BONUS + TEST_OS_BONUS;
}
EOF

cat > "$WS/lib_wrap/src/lib.pion" <<'EOF'
extern "C" fn dep_prod_val() -> Int = "dep_prod_val"
pub extern "C" fn native_answer() -> Int = "native_answer"

pub fn prod_val() -> Int {
  dep_prod_val()
}
EOF

cat > "$WS/lib_wrap/src/lib_test.pion" <<'EOF'
test "lib_wrap standalone test uses its own [link.test] shim" {
  if prod_val() != 10 { panic("prod_val mismatch") }
  if native_answer() != 17 { panic("native_answer shim mismatch") }
}
EOF

# Optionally build a real static archive `libtestextra.a` to verify `[link.test] search_paths + libs`
# (skipped only on Windows MSVC toolchains lacking POSIX `ar`).
HAS_EXTRA_LIB=0
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
case "$UNAME_S" in
  Linux|Darwin)
    if command -v "${CC:-cc}" >/dev/null 2>&1 && command -v ar >/dev/null 2>&1; then
      cat > "$WS/host/csrc/extra_lib.c" <<'EOF'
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
  cat > "$WS/host/pion.toml" <<'EOF'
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
  cat > "$WS/host/pion.toml" <<'EOF'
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

cat > "$WS/host/csrc/real.c" <<'EOF'
#include <stdint.h>
int64_t native_answer(void) {
  return 42;
}
EOF

cat > "$WS/host/csrc/host_test_helper.c" <<'EOF'
#include <stdint.h>
int64_t host_test_val(void) {
  return HOST_TEST_VAL;
}
EOF

cat > "$WS/host/src/main.pion" <<'EOF'
import "lib_wrap"

pub fn main(world : World) -> Int {
  io_println(
    world,
    "prod=" + lib_wrap::prod_val().to_string() + " answer=" + lib_wrap::native_answer().to_string(),
  )
  0
}
EOF

if [ "$HAS_EXTRA_LIB" -eq 1 ]; then
  cat > "$WS/host/src/host_test.pion" <<'EOF'
import "lib_wrap"

extern "C" fn host_test_val() -> Int = "host_test_val"
extern "C" fn extra_lib_val() -> Int = "extra_lib_val"

test "host test uses real native_answer (no dup symbol) and own [link.test] c_sources + libs" {
  if lib_wrap::prod_val() != 10 { panic("prod_val mismatch") }
  if lib_wrap::native_answer() != 42 { panic("expected host real native_answer == 42") }
  if host_test_val() != 99 { panic("host_test_val mismatch") }
  if extra_lib_val() != 77 { panic("extra_lib_val mismatch") }
}
EOF
else
  cat > "$WS/host/src/host_test.pion" <<'EOF'
import "lib_wrap"

extern "C" fn host_test_val() -> Int = "host_test_val"

test "host test uses real native_answer (no dup symbol) and own [link.test] c_sources" {
  if lib_wrap::prod_val() != 10 { panic("prod_val mismatch") }
  if lib_wrap::native_answer() != 42 { panic("expected host real native_answer == 42") }
  if host_test_val() != 99 { panic("host_test_val mismatch") }
}
EOF
fi

# 1. Production build of `host` ignores `[link.test]` in both `lib_wrap` and `host`.
"$PIONC" build --release -o "$TMP/host_bin" "$WS/host"
PROD_OUT="$("$TMP/host_bin" | tr -d '\r')"
if [ "$PROD_OUT" != "prod=10 answer=42" ]; then
  echo "FAIL: expected 'prod=10 answer=42', got '$PROD_OUT'" >&2
  exit 1
fi

# 2. `pionc test --release lib_wrap` links lib_wrap's `[link.test]` + `[link.test.<os>]`.
TEST_LOG="$TMP/lib_wrap_test.log"
if ! "$PIONC" test --release "$WS/lib_wrap" >"$TEST_LOG" 2>&1; then
  echo "FAIL: pionc test --release lib_wrap failed" >&2
  cat "$TEST_LOG" >&2
  exit 1
fi
grep -q "1 passed; 0 failed" "$TEST_LOG" || {
  echo "FAIL: expected 1 passed in lib_wrap test" >&2
  cat "$TEST_LOG" >&2
  exit 1
}

# 3. `pionc test --release host` shares zero-copy CAS HITs on prod.c and real.c from step 1,
#    links host's real.c (NO duplicate symbol with lib_wrap's test_shim.c!), and links host's own
#    `[link.test]` c_sources + libs.
HOST_LOG="$TMP/host_test.log"
if ! PION_CAS_TRACE=1 "$PIONC" test --release "$WS/host" >"$HOST_LOG" 2>&1; then
  echo "FAIL: pionc test --release host failed (duplicate symbol or missing host [link.test])" >&2
  cat "$HOST_LOG" >&2
  exit 1
fi
grep -q "prod.c HIT" "$HOST_LOG" || {
  echo "FAIL: expected zero-copy CAS HIT for dep prod.c during pionc test --release host" >&2
  cat "$HOST_LOG" >&2
  exit 1
}
grep -q "real.c HIT" "$HOST_LOG" || {
  echo "FAIL: expected zero-copy CAS HIT for host real.c during pionc test --release host" >&2
  cat "$HOST_LOG" >&2
  exit 1
}
grep -q "1 passed; 0 failed" "$HOST_LOG" || {
  echo "FAIL: expected 1 passed in host test" >&2
  cat "$HOST_LOG" >&2
  exit 1
}

# 4. Isolated C-only edit to `lib_wrap/csrc/test_shim.c` (WITHOUT touching any `.pion` file)
#    must invalidate `testmeta`/`testbin` CAS and cause the existing test assertion to fail.
cat > "$WS/lib_wrap/csrc/test_shim.c" <<'EOF'
#include <stdint.h>
int64_t native_answer(void) {
  return 100 + PROD_BASE + TEST_BONUS + TEST_OS_BONUS;
}
EOF
if "$PIONC" test --release "$WS/lib_wrap" >"$TMP/c_edit_fail.log" 2>&1; then
  echo "FAIL: editing only [link.test] test_shim.c must invalidate CAS and fail stale assertion" >&2
  cat "$TMP/c_edit_fail.log" >&2
  exit 1
fi
cat > "$WS/lib_wrap/src/lib_test.pion" <<'EOF'
test "lib_wrap standalone test uses its own [link.test] shim" {
  if prod_val() != 10 { panic("prod_val mismatch") }
  if native_answer() != 117 { panic("native_answer shim mismatch after edit") }
}
EOF
if ! "$PIONC" test --release "$WS/lib_wrap" >"$TEST_LOG" 2>&1; then
  echo "FAIL: pionc test --release lib_wrap failed after updating assertion to 117" >&2
  cat "$TEST_LOG" >&2
  exit 1
fi

# 5. Missing c_source in dep `lib_wrap`'s `[link.test]` must NOT break `pionc build host` OR `pionc test host`.
cat > "$WS/lib_wrap/pion.toml" <<'EOF'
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
if ! "$PIONC" test --release "$WS/host" >"$HOST_LOG" 2>&1; then
  echo "FAIL: unselected dep's missing [link.test] c_source must not break host test" >&2
  cat "$HOST_LOG" >&2
  exit 1
fi

# 6. Missing c_source in `host`'s own `[link.test]` does NOT break `pionc build host`, and DOES fail `pionc test host`.
cat > "$WS/host/pion.toml" <<'EOF'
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
PROD_OUT3="$("$TMP/host_bin3" | tr -d '\r')"
if [ "$PROD_OUT3" != "prod=10 answer=42" ]; then
  echo "FAIL: build should ignore missing [link.test] c_source, got '$PROD_OUT3'" >&2
  exit 1
fi
if "$PIONC" test --release "$WS/host" >"$TMP/missing_test.log" 2>&1; then
  echo "FAIL: pionc test must fail on missing [link.test] c_source" >&2
  exit 1
fi
grep -q "c_source does not exist" "$TMP/missing_test.log" || {
  echo "FAIL: expected 'c_source does not exist' diagnostic" >&2
  cat "$TMP/missing_test.log" >&2
  exit 1
}

# 7. Unknown `[link.*]` / `[link.test.*]` section names fail `pionc check` with line numbers.
mkdir -p "$WS/bad_sec/src"
cat > "$WS/bad_sec/src/main.pion" <<'EOF'
pub fn main() -> Int { 0 }
EOF
for bad in "link.test.freebsd" "link.tests" "link.foo"; do
  cat > "$WS/bad_sec/pion.toml" <<EOF
[package]
name = "bad_sec"
version = "0.1.0"

[$bad]
libs = ["x"]
EOF
  if "$PIONC" check "$WS/bad_sec" >"$TMP/bad_sec.log" 2>&1; then
    echo "FAIL: pionc check must reject unknown link section [$bad]" >&2
    exit 1
  fi
  grep -q "unknown link section" "$TMP/bad_sec.log" || {
    echo "FAIL: expected 'unknown link section' for [$bad]" >&2
    cat "$TMP/bad_sec.log" >&2
    exit 1
  }
done

echo "p_link_test_section: PASS"
