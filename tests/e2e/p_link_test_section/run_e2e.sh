#!/bin/sh
# E2E: `[link.test]` and `[link.test.<os>]` test-only native link sections in `pion.toml`.
# Verifies:
#   1. `pionc build` ignores `[link.test]` / `[link.test.<os>]` completely (including missing test c_sources).
#   2. `pionc test` compiles & links both direct and transitive workspace deps' `[link.test]` + `[link.test.<os>]`
#      `c_sources` / `cc_flags`, inheriting base `[link]` `cc_flags` while preserving zero-copy CAS sharing
#      on production `[link] c_sources`.
#   3. Editing a `[link.test]` C source invalidates `testmeta`/`testbin` CAS cleanly.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export PION_CACHE_DIR="$TMP/cas"
mkdir -p "$PION_CACHE_DIR"

WS="$TMP/ws"
mkdir -p "$WS/dep_ffi/src" "$WS/dep_ffi/csrc" "$WS/app/src" "$WS/app/csrc"

cat > "$WS/dep_ffi/pion.toml" <<'EOF'
[package]
name = "dep_ffi"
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

cat > "$WS/dep_ffi/csrc/prod.c" <<'EOF'
#include <stdint.h>
int64_t dep_prod_val(void) {
#ifdef TEST_BONUS
  return -999;
#else
  return PROD_BASE;
#endif
}
EOF

cat > "$WS/dep_ffi/csrc/test_shim.c" <<'EOF'
#include <stdint.h>
int64_t dep_test_sum(void) {
  return PROD_BASE + TEST_BONUS + TEST_OS_BONUS;
}
EOF

cat > "$WS/dep_ffi/src/lib.pion" <<'EOF'
extern "C" fn dep_prod_val() -> Int = "dep_prod_val"
pub extern "C" fn dep_test_sum() -> Int = "dep_test_sum"

pub fn prod_val() -> Int {
  dep_prod_val()
}
EOF

cat > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep_ffi = { path = "../dep_ffi" }

[link.test]
c_sources = ["csrc/app_test_helper.c"]
cc_flags = ["-DAPP_TEST_VAL=42"]
EOF

cat > "$WS/app/csrc/app_test_helper.c" <<'EOF'
#include <stdint.h>
int64_t app_test_val(void) {
  return APP_TEST_VAL;
}
EOF

cat > "$WS/app/src/main.pion" <<'EOF'
import "dep_ffi"

pub fn main(world : World) -> Int {
  io_println(world, "prod=" + dep_ffi::prod_val().to_string())
  0
}
EOF

cat > "$WS/app/src/app_test.pion" <<'EOF'
import "dep_ffi"

extern "C" fn app_test_val() -> Int = "app_test_val"

test "transitive and direct [link.test] native C sources work" {
  if dep_ffi::prod_val() != 10 { panic("prod_val mismatch") }
  if dep_ffi::dep_test_sum() != 17 { panic("dep_test_sum mismatch") }
  if app_test_val() != 42 { panic("app_test_val mismatch") }
}
EOF

# 1. Production build ignores [link.test], compiles prod.c without TEST_BONUS, and runs cleanly.
"$PIONC" build --release -o "$TMP/app_bin" "$WS/app"
PROD_OUT="$("$TMP/app_bin")"
if [ "$PROD_OUT" != "prod=10" ]; then
  echo "FAIL: expected prod=10, got '$PROD_OUT'" >&2
  exit 1
fi

# 2. `pionc test --release` shares prod.c CAS object (HIT!) and links transitive + direct [link.test] C shims.
TEST_LOG="$TMP/test_trace.log"
if ! PION_CAS_TRACE=1 "$PIONC" test --release "$WS/app" >"$TEST_LOG" 2>&1; then
  echo "FAIL: pionc test --release failed in step 2" >&2
  cat "$TEST_LOG" >&2
  exit 1
fi
grep -q "prod.c HIT" "$TEST_LOG" || {
  echo "FAIL: expected zero-copy CAS HIT for production prod.c during pionc test --release" >&2
  cat "$TEST_LOG" >&2
  exit 1
}
grep -q "1 passed; 0 failed" "$TEST_LOG" || {
  echo "FAIL: expected 1 passed in pionc test --release" >&2
  cat "$TEST_LOG" >&2
  exit 1
}

# 3. Editing dep_ffi/csrc/test_shim.c invalidates testmeta/testbin CAS cleanly.
cat > "$WS/dep_ffi/csrc/test_shim.c" <<'EOF'
#include <stdint.h>
int64_t dep_test_sum(void) {
  return 100 + PROD_BASE + TEST_BONUS + TEST_OS_BONUS;
}
EOF
cat > "$WS/app/src/app_test.pion" <<'EOF'
import "dep_ffi"

extern "C" fn app_test_val() -> Int = "app_test_val"

test "transitive and direct [link.test] native C sources work" {
  if dep_ffi::prod_val() != 10 { panic("prod_val mismatch") }
  if dep_ffi::dep_test_sum() != 117 { panic("dep_test_sum mismatch after edit") }
  if app_test_val() != 42 { panic("app_test_val mismatch") }
}
EOF
if ! "$PIONC" test --release "$WS/app" >"$TEST_LOG" 2>&1; then
  echo "FAIL: pionc test --release failed in step 3" >&2
  cat "$TEST_LOG" >&2
  exit 1
fi

# 4. Missing c_source in [link.test] does NOT break `pionc build`, and DOES fail `pionc test`.
cat > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep_ffi = { path = "../dep_ffi" }

[link.test]
c_sources = ["csrc/does_not_exist.c"]
EOF
"$PIONC" build --release -o "$TMP/app_bin2" "$WS/app"
PROD_OUT2="$("$TMP/app_bin2")"
if [ "$PROD_OUT2" != "prod=10" ]; then
  echo "FAIL: build should ignore missing [link.test] c_source, got '$PROD_OUT2'" >&2
  exit 1
fi
if "$PIONC" test --release "$WS/app" >"$TMP/missing_test.log" 2>&1; then
  echo "FAIL: pionc test must fail on missing [link.test] c_source" >&2
  exit 1
fi
grep -q "c_source does not exist" "$TMP/missing_test.log" || {
  echo "FAIL: expected 'c_source does not exist' diagnostic" >&2
  cat "$TMP/missing_test.log" >&2
  exit 1
}

echo "p_link_test_section: PASS"
