#!/bin/sh
# E2E: `pionc test --no-run [-o <out>]` and decoupled dependency cache env vars
# (`PION_DEP_CACHE_DIR`, `PION_GIT_CACHE_DIR`, `PION_REGISTRY_CACHE_DIR`).
set -eu
# This suite counts links, test-binary runs, batches and CAS files: run every
# test (the `testres/` cache would serve unchanged pure passes without them).
export PION_NO_TEST_CACHE=1
. "$(dirname -- "$0")/../lib.sh"
unset LIBRARY_PATH

# Clear caller-inherited dep-cache overrides so precedence tests stay hermetic.
unset PION_DEP_CACHE_DIR PION_GIT_CACHE_DIR PION_REGISTRY_CACHE_DIR PION_WASM_RT

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Reuse an existing warm ccver/ directory at zero cost; otherwise warm immutable
# compiler/linker probes once (with a 1-line C stub so `-march=x86-64` and
# `ld`/`cc --version`/libSystem probes are all populated).
_nr_ccver_nonempty() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 1
  for _cf in "$1"/*; do
    [ -f "$_cf" ] && return 0
  done
  return 1
}
CCVER_SEED=""
if _nr_ccver_nonempty "${PION_E2E_CCVER_SEED:-}"; then
  CCVER_SEED="$PION_E2E_CCVER_SEED"
elif [ -n "${PION_CACHE_DIR:-}" ] && _nr_ccver_nonempty "$PION_CACHE_DIR/ccver"; then
  CCVER_SEED="$PION_CACHE_DIR/ccver"
else
  CCVER_SEED_CAS="$TMP_DIR/ccver_seed"
  mkdir -p "$TMP_DIR/ccver_pkg/src" "$CCVER_SEED_CAS"
  cat > "$TMP_DIR/ccver_pkg/pion.toml" <<'EOF'
[package]
name = "ccseed"
version = "0.1.0"

[link]
c_sources = ["s.c"]
EOF
  printf 'int ccseed_val(void) { return 1; }\n' > "$TMP_DIR/ccver_pkg/s.c"
  printf 'extern "C" fn ccseed_val() -> Int = "ccseed_val"\npub fn main() -> Int { unsafe { ccseed_val() } }\n' > "$TMP_DIR/ccver_pkg/src/main.pion"
  if PION_CACHE_DIR="$CCVER_SEED_CAS" "$PIONC" build -o "$TMP_DIR/ccseed_bin" "$TMP_DIR/ccver_pkg" >/dev/null 2>&1 && _nr_ccver_nonempty "$CCVER_SEED_CAS/ccver"; then
    CCVER_SEED="$CCVER_SEED_CAS/ccver"
  fi
fi
if [ -n "$CCVER_SEED" ]; then
  export PION_E2E_CCVER_SEED="$CCVER_SEED"
fi
nr_seed_ccver() { # <cas-dir>
  [ -n "$CCVER_SEED" ] || return 0
  [ ! -d "$1/ccver" ] || return 0
  mkdir -p "$1/ccver"
  for _sf in "$CCVER_SEED"/*; do
    [ -f "$_sf" ] || continue
    _df="$1/ccver/${_sf##*/}"
    ln "$_sf" "$_df" 2>/dev/null || cp -f "$_sf" "$_df"
  done
}

# Helpers in the shell instead of one python3 start-up each (they ran ~30 times;
# each python3 start costs ~60 ms on the macOS runners). Same bytes, same digests.
sha256_of() { # <file> -> lower-case hex sha256 of its bytes
  if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$1" | cut -c1-64; else shasum -a 256 < "$1" | cut -c1-64; fi
}
fill_bytes() { # <char> <count> <file>: exactly <count> copies of <char>, no newline
  head -c "$2" /dev/zero | tr '\0' "$1" > "$3"
}
json_first_binary() { # <json-file>: extract binaries[0].binary (POSIX paths)
  sed -n 's/.*"binary"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -n 1
}
assert_no_uc_bins() { # <testbin-dir>: fail if any non-.o file remains
  [ -d "$1" ] || return 0
  for _tb_entry in "$1"/*; do
    [ -e "$_tb_entry" ] || continue
    case "$_tb_entry" in
      *.o) ;;
      *) echo "FAIL: unexpected uncacheable test binary left in $1: $_tb_entry" >&2; exit 1 ;;
    esac
  done
}

# Minimal fixtures shared by dep_cache_group (isolated per group dir, zero pionc calls).
init_dep_fixtures() {
  NO_NODE_DIR="$TMP/no_node_bin"
  mkdir -p "$NO_NODE_DIR"
  PKG1="$TMP/pkg1"
  mkdir -p "$PKG1/src"
  wf > "$PKG1/pion.toml" <<'EOF'
[package]
name = "norun_pkg"
version = "0.1.0"
EOF
  wf > "$PKG1/src/lib.pion" <<'EOF'
pub fn add(a : Int, b : Int) -> Int {
  a + b
}
EOF
  wf > "$PKG1/lib_test.pion" <<'EOF'
test "alpha" {
  debug_assert(add(2, 3) == 5, "alpha")
}

test "beta_panics" {
  panic("beta_panics must not execute under --no-run")
}

test "gamma" {
  if add(10, 20) != 30 {
    panic("gamma")
  }
}
EOF
  WS="$TMP/ws"
  mkdir -p "$WS/pkg_a/src"
  wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["pkg_a"]
EOF
  wf > "$WS/pkg_a/pion.toml" <<'EOF'
[package]
name = "pkg_a"
version = "0.1.0"
EOF
  wf > "$WS/pkg_a/src/lib.pion" <<'EOF'
pub fn a() -> Int { 1 }
EOF
  wf > "$WS/pkg_a/a_test.pion" <<'EOF'
test "a1" { debug_assert(a() == 1, "a1") }
EOF
  P_GOOD="$TMP/p_good"
  P_BAD="$TMP/p_bad"
  mkdir -p "$P_GOOD/src" "$P_BAD/src"
  wf > "$P_GOOD/pion.toml" <<'EOF'
[package]
name = "good"
version = "0.1.0"
EOF
  wf > "$P_GOOD/src/lib.pion" <<'EOF'
test "good_ok" { debug_assert(true, "ok") }
EOF
  wf > "$P_BAD/pion.toml" <<'EOF'
[package]
name = "bad"
version = "0.1.0"
EOF
  wf > "$P_BAD/src/lib.pion" <<'EOF'
test "bad_err" { let x : Int = "not_an_int" }
EOF
}

no_run() {
# ---------------------------------------------------------------------------
# 1. Single package `--no-run` (dev + --release), failing test NOT executed,
#    exact ordered test list, direct binary index invocation, warm CAS HIT.
# ---------------------------------------------------------------------------
PKG1="$TMP/pkg1"
mkdir -p "$PKG1/src"
wf > "$PKG1/pion.toml" <<'EOF'
[package]
name = "norun_pkg"
version = "0.1.0"
EOF
wf > "$PKG1/src/lib.pion" <<'EOF'
pub fn add(a : Int, b : Int) -> Int {
  a + b
}
EOF
wf > "$PKG1/lib_test.pion" <<'EOF'
test "alpha" {
  debug_assert(add(2, 3) == 5, "alpha")
}

test "beta_panics" {
  panic("beta_panics must not execute under --no-run")
}

test "gamma" {
  if add(10, 20) != 30 {
    panic("gamma")
  }
}
EOF

CAS1="$TMP/cas1"
nr_seed_ccver "$CAS1"
OUT_JSON="$TMP/pkg1_norun.json"
PION_CACHE_DIR="$CAS1" "$PIONC" test --no-run --json "$PKG1" > "$OUT_JSON"

# Warm second run hits testmeta CAS without rebuilding
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS1" "$PIONC" test --no-run --json "$PKG1" > "$TMP/pkg1_warm.json" 2>"$TMP/pkg1_warm.trace"
grep -q 'testmeta=norun_pkg HIT okey=' "$TMP/pkg1_warm.trace"

# Text mode output
PION_CACHE_DIR="$CAS1" "$PIONC" test --no-run "$PKG1" > "$TMP/pkg1_text.out"
grep -q 'built norun_pkg (3 test(s)):' "$TMP/pkg1_text.out"
grep -q 'test build: ok. 1 binary(ies), 3 test(s) (not run)' "$TMP/pkg1_text.out"

# Release mode + `-o <out>` atomic copy out of CAS (survives CAS deletion)
OUT_BIN="$TMP/exported/my_test_bin"
PION_CACHE_DIR="$CAS1" "$PIONC" test --release --no-run --json -o "$OUT_BIN" "$PKG1" > "$TMP/pkg1_rel_out.json"

# ---------------------------------------------------------------------------
# 2. Tiny CAS budget (`PION_CACHE_MAX_KB=1`): keep_keys protects returned testbin
# ---------------------------------------------------------------------------
CAS_TINY="$TMP/cas_tiny"
PION_CACHE_DIR="$CAS_TINY" PION_CACHE_MAX_KB=1 "$PIONC" test --no-run --json "$PKG1" > "$TMP/pkg1_tiny.json"

# ---------------------------------------------------------------------------
# 3. `--filter`, multi-package workspace, bare `.pion` file, and `-o` error guards
# ---------------------------------------------------------------------------
CAS2="$TMP/cas2"
nr_seed_ccver "$CAS2"
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run --filter gamma --json "$PKG1" > "$TMP/pkg1_flt.json"

# Zero matches under --filter: succeeds without -o, fails cleanly with -o
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run --filter __no_such_test__ --json "$PKG1" > "$TMP/pkg1_flt0.json"
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run --filter __no_such_test__ -o "$TMP/should_not_exist" --json "$PKG1" > "$TMP/err_flt0.json" 2>&1; then
  echo "FAIL: -o with 0 matched tests unexpectedly succeeded" >&2
  exit 1
fi
[ ! -e "$TMP/should_not_exist" ]

# -o without --no-run must fail
if PION_CACHE_DIR="$CAS2" "$PIONC" test -o "$TMP/bad_out" --json "$PKG1" > "$TMP/err_no_norun.json" 2>&1; then
  echo "FAIL: -o without --no-run unexpectedly succeeded" >&2
  exit 1
fi
grep -q -- '--output/-o requires --no-run' "$TMP/err_no_norun.json"

# -o pointing to existing directory must fail
mkdir -p "$TMP/dir_target"
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/dir_target" --json "$PKG1" > "$TMP/err_dir.json" 2>&1; then
  echo "FAIL: -o directory unexpectedly succeeded" >&2
  exit 1
fi

# Workspace with 2 tested packages + 1 zero-test package
WS="$TMP/ws"
mkdir -p "$WS/pkg_a/src" "$WS/pkg_b/src" "$WS/pkg_zero/src"
wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["pkg_a", "pkg_b", "pkg_zero"]
EOF
wf > "$WS/pkg_a/pion.toml" <<'EOF'
[package]
name = "pkg_a"
version = "0.1.0"
EOF
wf > "$WS/pkg_a/src/lib.pion" <<'EOF'
pub fn a() -> Int { 1 }
EOF
wf > "$WS/pkg_a/a_test.pion" <<'EOF'
test "a1" { debug_assert(a() == 1, "a1") }
EOF
wf > "$WS/pkg_b/pion.toml" <<'EOF'
[package]
name = "pkg_b"
version = "0.1.0"
EOF
wf > "$WS/pkg_b/src/lib.pion" <<'EOF'
pub fn b() -> Int { 2 }
EOF
wf > "$WS/pkg_b/b_test.pion" <<'EOF'
test "b1" { debug_assert(b() == 2, "b1") }
EOF
wf > "$WS/pkg_zero/pion.toml" <<'EOF'
[package]
name = "pkg_zero"
version = "0.1.0"
EOF
wf > "$WS/pkg_zero/src/lib.pion" <<'EOF'
pub fn z() -> Int { 0 }
EOF

PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run --json "$WS" > "$TMP/ws_norun.json"

# Multi-binary workspace with -o must fail cleanly without creating file
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/ws_multi_out" --json "$WS" > "$TMP/err_ws_multi.json" 2>&1; then
  echo "FAIL: -o with 2 binaries unexpectedly succeeded" >&2
  exit 1
fi
[ ! -e "$TMP/ws_multi_out" ]

# Selecting one package with -p + -o succeeds
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -p pkg_b --output="$TMP/ws_b_bin" --json "$WS" > "$TMP/ws_b.json"

# -o overlapping package inputs (src/*.pion, *_test.pion, pion.toml) must fail without modifying them;
# non-colliding package-internal output path must still succeed.
LIB_SHA_BEFORE="$(sha256_of "$PKG1/src/lib.pion")"
TEST_SHA_BEFORE="$(sha256_of "$PKG1/lib_test.pion")"
TOML_SHA_BEFORE="$(sha256_of "$PKG1/pion.toml")"
for BAD_TARGET in "$PKG1/src/lib.pion" "$PKG1/lib_test.pion" "$PKG1/pion.toml"; do
  if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$BAD_TARGET" --json "$PKG1" > "$TMP/err_pkg_overlap.json" 2>&1; then
    echo "FAIL: -o overlapping package input $BAD_TARGET unexpectedly succeeded" >&2
    exit 1
  fi
  grep -q 'overlaps input' "$TMP/err_pkg_overlap.json"
done
[ "$(sha256_of "$PKG1/src/lib.pion")" = "$LIB_SHA_BEFORE" ]
[ "$(sha256_of "$PKG1/lib_test.pion")" = "$TEST_SHA_BEFORE" ]
[ "$(sha256_of "$PKG1/pion.toml")" = "$TOML_SHA_BEFORE" ]
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$PKG1/out_pkg_bin" --json "$PKG1" > "$TMP/pkg1_inner_out.json"

# Single-member call inside virtual workspace must protect enclosing workspace pion.toml & pion.lock!
printf '# lock sentinel\n' > "$WS/pion.lock"
WS_TOML_SHA="$(sha256_of "$WS/pion.toml")"
WS_LOCK_SHA="$(sha256_of "$WS/pion.lock")"
for WS_PROT in "$WS/pion.toml" "$WS/pion.lock"; do
  if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$WS_PROT" --json "$WS/pkg_a" > "$TMP/err_ws_parent.json" 2>&1; then
    echo "FAIL: single-member -o overlapping enclosing workspace $WS_PROT unexpectedly succeeded" >&2
    exit 1
  fi
  grep -q 'overlaps input' "$TMP/err_ws_parent.json"
done
[ "$(sha256_of "$WS/pion.toml")" = "$WS_TOML_SHA" ]
[ "$(sha256_of "$WS/pion.lock")" = "$WS_LOCK_SHA" ]
rm -f "$WS/pion.lock"

# Native `[link.test] c_sources` AND included project headers (`value.h`) must be protected
# from `-o` overwrite on BOTH cold compile AND warm CAS hit!
C_PKG="$TMP/c_link_pkg"
mkdir -p "$C_PKG/src"
wf > "$C_PKG/pion.toml" <<'EOF'
[package]
name = "c_link_pkg"
version = "0.1.0"

[link.test]
c_sources = ["helper.c"]
EOF
wf > "$C_PKG/value.h" <<'EOF'
#define C_LINK_VALUE 42
EOF
wf > "$C_PKG/helper.c" <<'EOF'
#include <stdint.h>
#include "value.h"
int64_t c_link_helper(void) { return C_LINK_VALUE; }
EOF
wf > "$C_PKG/src/lib.pion" <<'EOF'
pub fn id(x : Int) -> Int { x }
EOF
wf > "$C_PKG/c_test.pion" <<'EOF'
extern "C" fn c_link_helper() -> Int64 = "c_link_helper"
test "c_helper" { debug_assert(unsafe { c_link_helper() } == 42L, "c_helper") }
EOF
C_SHA_BEFORE="$(sha256_of "$C_PKG/helper.c")"
H_SHA_BEFORE="$(sha256_of "$C_PKG/value.h")"
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$C_PKG/helper.c" --json "$C_PKG" > "$TMP/err_c_overlap.json" 2>&1; then
  echo "FAIL: -o overlapping [link.test] c_sources unexpectedly succeeded" >&2
  exit 1
fi
grep -q 'overlaps input' "$TMP/err_c_overlap.json"
# Cold compile: value.h must be rejected via compiler depfile
CAS_CHDR="$TMP/cas_chdr"
nr_seed_ccver "$CAS_CHDR"
if PION_CACHE_DIR="$CAS_CHDR" "$PIONC" test --no-run -o "$C_PKG/value.h" --json "$C_PKG" > "$TMP/err_h_cold.json" 2>&1; then
  echo "FAIL: cold compile -o overlapping included header value.h unexpectedly succeeded" >&2
  exit 1
fi
grep -q 'overlaps input' "$TMP/err_h_cold.json"
[ "$(sha256_of "$C_PKG/value.h")" = "$H_SHA_BEFORE" ]
# Warm CAS hit (normal build first, then retry -o value.h against warm CAS + testmeta)
PION_CACHE_DIR="$CAS_CHDR" "$PIONC" test --no-run -o "$TMP/c_link_ok_bin" --json "$C_PKG" > "$TMP/c_link_ok.json"
if PION_CACHE_DIR="$CAS_CHDR" "$PIONC" test --no-run -o "$C_PKG/value.h" --json "$C_PKG" > "$TMP/err_h_warm.json" 2>&1; then
  echo "FAIL: warm CAS hit -o overlapping included header value.h unexpectedly succeeded" >&2
  exit 1
fi
grep -q 'overlaps input' "$TMP/err_h_warm.json"
[ "$(sha256_of "$C_PKG/helper.c")" = "$C_SHA_BEFORE" ]
[ "$(sha256_of "$C_PKG/value.h")" = "$H_SHA_BEFORE" ]

# Unparseable C depfile (e.g. cc_flags = ["-MP"]): exporting to a NEW path succeeds,
# while overwriting an EXISTING file (such as value.h) fails closed!
C_MP_PKG="$TMP/c_mp_pkg"
mkdir -p "$C_MP_PKG/src"
wf > "$C_MP_PKG/pion.toml" <<'EOF'
[package]
name = "c_mp_pkg"
version = "0.1.0"

[link.test]
c_sources = ["helper.c"]
cc_flags = ["-MP"]
EOF
cp "$C_PKG/value.h" "$C_MP_PKG/value.h"
cp "$C_PKG/helper.c" "$C_MP_PKG/helper.c"
cp "$C_PKG/src/lib.pion" "$C_MP_PKG/src/lib.pion"
cp "$C_PKG/c_test.pion" "$C_MP_PKG/c_test.pion"
CAS_MP="$TMP/cas_mp"
nr_seed_ccver "$CAS_MP"
PION_CACHE_DIR="$CAS_MP" "$PIONC" test --no-run -o "$TMP/c_mp_new_bin" --json "$C_MP_PKG" > "$TMP/c_mp_ok.json"
MP_H_SHA="$(sha256_of "$C_MP_PKG/value.h")"
if PION_CACHE_DIR="$CAS_MP" "$PIONC" test --no-run -o "$C_MP_PKG/value.h" --json "$C_MP_PKG" > "$TMP/err_mp_exist.json" 2>&1; then
  echo "FAIL: -MP incomplete depfile unexpectedly allowed overwriting existing value.h" >&2
  exit 1
fi
[ "$(sha256_of "$C_MP_PKG/value.h")" = "$MP_H_SHA" ]

# Symlink + `..` OS path semantics (both directions):
# `dir_a/sub -> dir_b/deep` means `dir_a/sub/../t.pion` resolves to `dir_b/t.pion`, NOT `dir_a/t.pion`!
mkdir -p "$TMP/symdot_a" "$TMP/symdot_b/deep"
ln -s "$TMP/symdot_b/deep" "$TMP/symdot_a/sub"
wf > "$TMP/symdot_a/t.pion" <<'EOF'
test "symdot_ok" { debug_assert(1 == 1, "ok") }
EOF
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/symdot_a/sub/../t.pion" --json "$TMP/symdot_a/t.pion" > "$TMP/symdot_ok.json"
wf > "$TMP/symdot_b/real_b.pion" <<'EOF'
test "symdot_b_ok" { debug_assert(2 == 2, "ok") }
EOF
B_SHA_BEFORE="$(sha256_of "$TMP/symdot_b/real_b.pion")"
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/symdot_a/sub/../real_b.pion" --json "$TMP/symdot_b/real_b.pion" > "$TMP/err_symdot_rev.json" 2>&1; then
  echo "FAIL: -o via symlink/.. colliding with dir_b input unexpectedly succeeded" >&2
  exit 1
fi
[ "$(sha256_of "$TMP/symdot_b/real_b.pion")" = "$B_SHA_BEFORE" ]

# Bare .pion file with --no-run -o (direct overlap + symlinked parent alias overlap, native + wasm32)
mkdir -p "$TMP/real_bare"
BARE="$TMP/real_bare/bare_test.pion"
ln -s "$TMP/real_bare" "$TMP/alias_bare"
wf > "$BARE" <<'EOF'
test "bare_ok" {
  debug_assert(1 + 1 == 2, "ok")
}
test "bare_boom" {
  panic("must not run")
}
EOF
BARE_SHA_BEFORE="$(sha256_of "$BARE")"
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$BARE" --json "$BARE" > "$TMP/err_overlap.json" 2>&1; then
  echo "FAIL: -o overlapping input file unexpectedly succeeded" >&2
  exit 1
fi
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/alias_bare/bare_test.pion" --json "$BARE" > "$TMP/err_alias_overlap.json" 2>&1; then
  echo "FAIL: -o overlapping symlinked-parent input file unexpectedly succeeded" >&2
  exit 1
fi
if PION_CACHE_DIR="$CAS2" "$PIONC" test --target wasm32 --no-run -o "$TMP/alias_bare/bare_test.pion" --json "$BARE" > "$TMP/err_wasm_alias_overlap.json" 2>&1; then
  echo "FAIL: wasm32 -o overlapping symlinked-parent input file unexpectedly succeeded" >&2
  exit 1
fi
# File symlink with a DIFFERENT basename pointing at the input file must fail.
ln -s "$BARE" "$TMP/real_bare/other_name.bin"
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/real_bare/other_name.bin" --json "$BARE" > "$TMP/err_file_sym_overlap.json" 2>&1; then
  echo "FAIL: -o file symlink (different basename) pointing to input unexpectedly succeeded" >&2
  exit 1
fi
grep -q 'overlaps input' "$TMP/err_file_sym_overlap.json"
# Non-existent -o colliding with non-existent enclosing workspace pion.lock must fail.
[ ! -e "$WS/pion.lock" ]
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$WS/pion.lock" --json "$WS/pkg_a" > "$TMP/err_missing_lock_overlap.json" 2>&1; then
  echo "FAIL: -o overlapping non-existent pion.lock unexpectedly succeeded" >&2
  exit 1
fi
grep -q 'overlaps input' "$TMP/err_missing_lock_overlap.json"
# Case-variant -o collision on case-insensitive filesystems (e.g. macOS APFS).
if [ -e "$TMP/real_bare/BARE_TEST.PION" ]; then
  if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/real_bare/BARE_TEST.PION" --json "$BARE" > "$TMP/err_case_overlap.json" 2>&1; then
    echo "FAIL: case-insensitive -o overlapping input unexpectedly succeeded" >&2
    exit 1
  fi
  grep -q 'overlaps input' "$TMP/err_case_overlap.json"
fi
[ "$(sha256_of "$BARE")" = "$BARE_SHA_BEFORE" ]
PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run -o "$TMP/bare_bin" --json "$BARE" > "$TMP/bare.json"

# Batch all section 1-3 JSON/binary checks + atomic create-exclusive race in one Python invocation
# BEFORE bare_cas.json runs with PION_CACHE_MAX_KB=1 on $CAS2 (which evicts earlier unpinned entries).
python3 -S - "$TMP" "$CAS1" "$OUT_BIN" "$PIONC" "$CAS_MP" "$C_MP_PKG" <<'PYEOF'
import json, os, shutil, subprocess, sys
tmp, cas1, out_bin, pionc, cas_mp, c_mp_pkg = sys.argv[1:7]

def load(name):
    return json.load(open(os.path.join(tmp, name)))

d = load("pkg1_norun.json")
assert d["ok"] is True and d["no_run"] is True and d["release"] is False, d
assert d["packages"] == ["norun_pkg"], d
assert d["deps_skipped"] == 0, d
assert len(d["binaries"]) == 1, d
b = d["binaries"][0]
assert b["package"] == "norun_pkg", b
assert b["tests"] == ["alpha", "beta_panics", "gamma"], b
assert b["files"] == ["lib_test.pion"] * 3, b
assert b["selected"] == [0, 1, 2], b
bin_path = b["binary"]
assert os.path.isfile(bin_path), f"missing binary {bin_path}"
assert subprocess.run([bin_path, "0"]).returncode == 0, "idx 0 failed"
assert subprocess.run([bin_path, "2"]).returncode == 0, "idx 2 failed"
assert subprocess.run([bin_path, "1"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0, "idx 1 did not panic"

# Exported release binary must survive CAS1 deletion.
shutil.rmtree(cas1)
d = load("pkg1_rel_out.json")
assert d["ok"] is True and d["no_run"] is True and d["release"] is True, d
b = d["binaries"][0]
assert b["binary"] == out_bin or b["binary"] == out_bin + ".exe", (b["binary"], out_bin)
assert os.path.isfile(b["binary"]), f"exported binary missing: {b['binary']}"
assert subprocess.run([b["binary"], "0"]).returncode == 0
assert subprocess.run([b["binary"], "2"]).returncode == 0
assert subprocess.run([b["binary"], "1"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0

d = load("pkg1_tiny.json")
bp = d["binaries"][0]["binary"]
assert os.path.isfile(bp), f"eviction deleted returned testbin: {bp}"
assert subprocess.run([bp, "0"]).returncode == 0

d = load("pkg1_flt.json")
b = d["binaries"][0]
assert b["tests"] == ["alpha", "beta_panics", "gamma"], b
assert b["selected"] == [2], b
assert subprocess.run([b["binary"], "2"]).returncode == 0

d = load("pkg1_flt0.json")
assert d["ok"] is True and d["binaries"] == [], d

d = load("ws_norun.json")
assert d["ok"] is True and d["no_run"] is True, d
assert len(d["binaries"]) == 2, d
names = [x["package"] for x in d["binaries"]]
assert names == ["pkg_a", "pkg_b"], names
for x in d["binaries"]:
    assert subprocess.run([x["binary"], "0"]).returncode == 0

d = load("ws_b.json")
assert len(d["binaries"]) == 1 and d["binaries"][0]["package"] == "pkg_b", d
assert subprocess.run([d["binaries"][0]["binary"], "0"]).returncode == 0

for name in ("pkg1_inner_out.json", "c_link_ok.json", "c_mp_ok.json"):
    d = load(name)
    assert d["ok"] is True and len(d["binaries"]) == 1, (name, d)
    assert subprocess.run([d["binaries"][0]["binary"], "0"]).returncode == 0, name

# Atomic create-exclusive race under incomplete deps: two concurrent exports to
# the SAME new path must yield exactly 1 success and 1 failure (no silent overwrite).
race_out = os.path.join(tmp, "c_mp_race_bin")
env = os.environ.copy()
env["PION_CACHE_DIR"] = cas_mp
procs = [
    subprocess.Popen(
        [pionc, "test", "--no-run", "-o", race_out, "--json", c_mp_pkg],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
    )
    for _ in range(2)
]
results = [(p.communicate(), p.returncode) for p in procs]
rcs = sorted(rc for _, rc in results)
assert rcs == [0, 1], f"expected [0, 1] from concurrent no-replace exports, got {results}"
assert subprocess.run([race_out, "0"]).returncode == 0

d = load("symdot_ok.json")
assert d["ok"] is True and len(d["binaries"]) == 1, d
symdot_t = os.path.join(tmp, "symdot_b", "t.pion")
assert os.path.isfile(symdot_t), f"expected output at OS-resolved path {symdot_t}"
assert subprocess.run([d["binaries"][0]["binary"], "0"]).returncode == 0

d = load("bare.json")
assert d["ok"] is True and d["no_run"] is True and len(d["binaries"]) == 1, d
b = d["binaries"][0]
assert b["tests"] == ["bare_ok", "bare_boom"], b
assert subprocess.run([b["binary"], "0"]).returncode == 0
PYEOF
rm -f "$PKG1/out_pkg_bin" "$PKG1/out_pkg_bin.exe" "$TMP/symdot_b/t.pion"

# Bare .pion file with --no-run WITHOUT -o under aggressive quota (keep_keys)
PION_CACHE_DIR="$CAS2" PION_CACHE_MAX_KB=1 "$PIONC" test --no-run --json "$BARE" > "$TMP/bare_cas.json"
grep -q '"ok"[[:space:]]*:[[:space:]]*true' "$TMP/bare_cas.json"
[ "$(grep -o '"package"[[:space:]]*:' "$TMP/bare_cas.json" | wc -l | tr -d ' ')" = "1" ]
BARE_CAS_BIN="$(json_first_binary "$TMP/bare_cas.json")"
[ -f "$BARE_CAS_BIN" ] || { echo "FAIL: bare CAS testbin missing: $BARE_CAS_BIN" >&2; exit 1; }
"$BARE_CAS_BIN" 0

# Partial multi-root failure in text mode must exit non-zero, build good, and NOT report "test build: ok."
P_GOOD="$TMP/p_good"
P_BAD="$TMP/p_bad"
mkdir -p "$P_GOOD/src" "$P_BAD/src"
wf > "$P_GOOD/pion.toml" <<'EOF'
[package]
name = "good"
version = "0.1.0"
EOF
wf > "$P_GOOD/src/lib.pion" <<'EOF'
test "good_ok" { debug_assert(true, "ok") }
EOF
wf > "$P_BAD/pion.toml" <<'EOF'
[package]
name = "bad"
version = "0.1.0"
EOF
wf > "$P_BAD/src/lib.pion" <<'EOF'
test "bad_err" { let x : Int = "not_an_int" }
EOF
if PION_CACHE_DIR="$CAS2" "$PIONC" test --no-run "$P_GOOD" "$P_BAD" > "$TMP/partial_out.txt" 2> "$TMP/partial_err.txt"; then
  echo "FAIL: partial multi-root failure unexpectedly exited 0" >&2
  exit 1
fi
grep -qF "built good " "$TMP/partial_out.txt"
if grep -qF "test build: ok." "$TMP/partial_out.txt"; then
  echo "FAIL: misleading ok line on partial multi-root failure" >&2
  exit 1
fi
grep -qF "test build: FAILED." "$TMP/partial_out.txt"

# ---------------------------------------------------------------------------
# 4. `--target wasm32 --no-run` (must succeed even without `node` in PATH!)
# ---------------------------------------------------------------------------
NO_NODE_DIR="$TMP/no_node_bin"
mkdir -p "$NO_NODE_DIR"
WASM_OUT="$TMP/pkg1_test.wasm"
PATH="$NO_NODE_DIR" PION_CACHE_DIR="$CAS2" "$PIONC" test --target wasm32 --no-run -o "$WASM_OUT" --json "$PKG1" > "$TMP/wasm_norun.json"

# Isolated pionc copy without runtime/pion_wasm_rt.mjs must omit `wasm_rt` from --json;
# pointing PION_WASM_RT at a directory must also omit `wasm_rt`, while a symlink to a script works.
ISO_WASM_DIR="$TMP/iso_wasm_bin"
mkdir -p "$ISO_WASM_DIR" "$TMP/wasm_rt_dir"
cp "$PIONC" "$ISO_WASM_DIR/pionc"
chmod +x "$ISO_WASM_DIR/pionc"
WASM_OUT_ISO="$TMP/pkg1_iso_test.wasm"
(cd "$ISO_WASM_DIR" && PATH="$NO_NODE_DIR" PION_CACHE_DIR="$CAS2" "$ISO_WASM_DIR/pionc" test --target wasm32 --no-run -o "$WASM_OUT_ISO" --json "$PKG1") > "$TMP/wasm_norun_iso.json"
(cd "$ISO_WASM_DIR" && PATH="$NO_NODE_DIR" PION_CACHE_DIR="$CAS2" PION_WASM_RT="$TMP/wasm_rt_dir" "$ISO_WASM_DIR/pionc" test --target wasm32 --no-run -o "$WASM_OUT_ISO" --json "$PKG1") > "$TMP/wasm_norun_dir.json"
printf '// fake rt\n' > "$TMP/fake_rt.mjs"
ln -s "$TMP/fake_rt.mjs" "$TMP/fake_rt_link.mjs"
(cd "$ISO_WASM_DIR" && PATH="$NO_NODE_DIR" PION_CACHE_DIR="$CAS2" PION_WASM_RT="$TMP/fake_rt_link.mjs" "$ISO_WASM_DIR/pionc" test --target wasm32 --no-run -o "$WASM_OUT_ISO" --json "$PKG1") > "$TMP/wasm_norun_link.json"
python3 -S - "$TMP" "$WASM_OUT" "$WASM_OUT_ISO" "$TMP/fake_rt_link.mjs" <<'PYEOF'
import json, os, shutil, subprocess, sys
tmp, want, want_iso, link_rt = sys.argv[1:5]
d = json.load(open(os.path.join(tmp, "wasm_norun.json")))
assert d["ok"] is True and d["no_run"] is True and d["target"] == "wasm32", d
assert d["binaries"][0]["binary"] == want, d
assert d["binaries"][0]["tests"] == ["alpha", "beta_panics", "gamma"], d
raw = open(want, "rb").read(4)
assert raw == b"\x00asm", f"not a wasm module: {raw!r}"
if "wasm_rt" in d:
    assert os.path.isfile(d["wasm_rt"]), f"wasm_rt reported non-existent path: {d['wasm_rt']}"
    if shutil.which("node"):
        assert subprocess.run(["node", d["wasm_rt"], want, "0"]).returncode == 0
        assert subprocess.run(["node", d["wasm_rt"], want, "2"]).returncode == 0

d = json.load(open(os.path.join(tmp, "wasm_norun_iso.json")))
assert d["ok"] is True and d["no_run"] is True and d["target"] == "wasm32", d
assert "wasm_rt" not in d, f"expected missing wasm_rt to be omitted, got: {d}"
assert open(want_iso, "rb").read(4) == b"\x00asm"

d = json.load(open(os.path.join(tmp, "wasm_norun_dir.json")))
assert d["ok"] is True and "wasm_rt" not in d, f"directory must not be reported as wasm_rt: {d}"

d = json.load(open(os.path.join(tmp, "wasm_norun_link.json")))
assert d["ok"] is True and d.get("wasm_rt") == link_rt, f"symlink to script should be accepted: {d}"
PYEOF
}

norun_files_group() {
# ---------------------------------------------------------------------------
# 4b. `binaries[].files`: per test, its source file relative to the package
#     directory, the same from a cold run, a `testmeta` HIT, a renamed file,
#     another checkout on the same CAS, `--filter` and `--target wasm32`.
# ---------------------------------------------------------------------------
FWS="$TMP/files_ws"
mkdir -p "$FWS/multi/src/sub" "$FWS/other/src"
printf '[workspace]\nmembers = ["multi", "other"]\n' > "$FWS/pion.toml"
printf '[package]\nname = "multi"\nversion = "0.1.0"\n' > "$FWS/multi/pion.toml"
printf '[package]\nname = "other"\nversion = "0.1.0"\n' > "$FWS/other/pion.toml"
wf > "$FWS/multi/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
test "inline_1" { debug_assert(one() == 1, "one") }
test "inline_2" { debug_assert(one() < 2, "two") }
EOF
printf 'pub fn two() -> Int { 2 }\n' > "$FWS/multi/src/no_tests.pion"
printf 'test "a_1" { debug_assert(one() == 1, "a") }\ntest "tab\\there" { debug_assert(two() == 2, "t") }\n' > "$FWS/multi/a_test.pion"
printf 'test "b_1" { debug_assert(two() == 2, "b") }\ntest "inline_1" { debug_assert(one() == 1, "same name") }\n' > "$FWS/multi/b two_test.pion"
printf 'test "o_1" { debug_assert(true, "o") }\n' > "$FWS/other/src/lib.pion"
FCAS="$TMP/files_cas"
nr_seed_ccver "$FCAS"
files_run() { # <name> <dir> [args...]: --no-run --json into files_<name>.json, CAS trace beside it
  fr_name=$1 fr_dir=$2
  shift 2
  PION_CAS_TRACE=1 PION_CACHE_DIR="$FCAS" "$PIONC" test --no-run --json "$@" "$fr_dir" > "$TMP/files_$fr_name.json" 2> "$TMP/files_$fr_name.trace"
}
files_run cold "$FWS"
files_run warm "$FWS"
files_run filter "$FWS" --filter b_1
(cd "$FWS/multi" && files_run member .)
cp -R "$FWS" "$TMP/files_ws_copy"
files_run copy "$TMP/files_ws_copy"
if grep -rlF "$TMP" "$FCAS/testmeta" > "$TMP/files_abs.txt"; then
  echo "FAIL: absolute path in a testmeta entry: $(cat "$TMP/files_abs.txt")" >&2
  exit 1
fi
files_run wasm "$FWS" --target wasm32
# Without a manifest each file keeps the path it was loaded from: two files of
# one name reached through a symlink stay apart, a directory gives its entries.
mkdir -p "$TMP/bare/real/deep"
printf 'test "top" { debug_assert(true, "t") }\n' > "$TMP/bare/b.pion"
printf 'test "linked" { debug_assert(true, "l") }\n' > "$TMP/bare/real/b.pion"
ln -s real/deep "$TMP/bare/link"
for FT in native wasm32; do
  if [ "$FT" = native ]; then set --; else set -- --target wasm32; fi
  (cd "$TMP" && files_run "bare_$FT" bare/b.pion "$@" bare/link/../b.pion)
  (cd "$TMP" && files_run "baredir_$FT" bare/real "$@")
done
# Same bytes and same order under new names, then a filtered cold run of a
# workspace whose entry does not exist yet.
mv "$FWS/multi/a_test.pion" "$FWS/multi/aa_test.pion"
mv "$FWS/multi/src/lib.pion" "$FWS/multi/src/entry.pion"
files_run renamed "$FWS"
files_run renamed_warm "$FWS"
printf '// edited\n' >> "$FWS/multi/aa_test.pion"
files_run filter_cold "$FWS" --filter b_1
# An entry cut at a group boundary must miss: a plain run still runs, and fails
# on, the test of the second file.
CUT="$TMP/files_cut"
CUTCAS="$TMP/files_cut_cas"
nr_seed_ccver "$CUTCAS"
mkdir -p "$CUT/src"
printf '[package]\nname = "cut"\nversion = "0.1.0"\n' > "$CUT/pion.toml"
printf 'test "good" { debug_assert(true, "g") }\n' > "$CUT/src/lib.pion"
printf 'test "bad" { panic("bad ran") }\n' > "$CUT/z_test.pion"
PION_CACHE_DIR="$CUTCAS" "$PIONC" test --no-run "$CUT" > /dev/null
python3 -S - "$CUTCAS/testmeta" <<'PYEOF'
import os, sys
(name,) = os.listdir(sys.argv[1])
path = os.path.join(sys.argv[1], name)
lines = open(path).read().splitlines(True)
assert lines[1:5] == ["1 src/lib.pion\n", "good\n", "1 z_test.pion\n", "bad\n"] and len(lines) == 6, lines
open(path, "w").write("".join(lines[:3]))
PYEOF
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CUTCAS" "$PIONC" test "$CUT" > "$TMP/files_cut.out" 2>&1; then
  echo "FAIL: a cut testmeta entry dropped the failing test: $(cat "$TMP/files_cut.out")" >&2
  exit 1
fi
grep -q 'testmeta=cut MISS key=' "$TMP/files_cut.out"
grep -q 'test cut::bad \.\.\. FAILED' "$TMP/files_cut.out"
python3 -S - "$TMP" <<'PYEOF'
import json, os, sys
tmp = sys.argv[1]
def load(name):
    d = json.load(open(os.path.join(tmp, "files_" + name + ".json")))
    for b in d["binaries"]:
        assert len(b["files"]) == len(b["tests"]), (name, b)
    return {b["package"]: b for b in d["binaries"]}
def pairs(b):
    return list(zip(b["tests"], b["files"]))
def trace(name):
    return open(os.path.join(tmp, "files_" + name + ".trace")).read()
def want(lib, a):
    b = "b two_test.pion"
    return [("inline_1", lib), ("inline_2", lib), ("a_1", a), ("tab\there", a), ("b_1", b), ("inline_1", b)]
old, new = want("src/lib.pion", "a_test.pion"), want("src/entry.pion", "aa_test.pion")
for name, exp in (("cold", old), ("warm", old), ("copy", old), ("wasm", old), ("renamed", new), ("renamed_warm", new)):
    d = load(name)
    assert pairs(d["multi"]) == exp, (name, d["multi"])
    assert pairs(d["other"]) == [("o_1", "src/lib.pion")], (name, d["other"])
assert pairs(load("member")["multi"]) == old
for t in ("native", "wasm32"):
    got = pairs(load("bare_" + t)[""])
    assert got == [("linked", "bare/link/../b.pion"), ("top", "bare/b.pion")], (t, got)
    got = pairs(load("baredir_" + t)[""])
    assert got == [("linked", "bare/real/b.pion")], (t, got)
for name, exp in (("filter", old), ("filter_cold", new)):
    d = load(name)
    b = d["multi"]
    assert list(d) == ["multi"] and pairs(b) == exp and [b["tests"][i] for i in b["selected"]] == ["b_1"], (name, d)
for name, hit in (("cold", False), ("warm", True), ("filter", True), ("member", True), ("copy", True), ("renamed", False), ("renamed_warm", True), ("filter_cold", False)):
    assert ("testmeta=multi HIT okey=" in trace(name)) == hit, (name, trace(name))
PYEOF
}

dep_cache_core() {
# ---------------------------------------------------------------------------
# 5. Decoupled dependency cache: PION_DEP_CACHE_DIR / PION_GIT_CACHE_DIR /
#    PION_REGISTRY_CACHE_DIR + offline rebuild after wiping PION_CACHE_DIR
# ---------------------------------------------------------------------------
GIT_DEP_SRC="$TMP/dep_repo"
mkdir -p "$GIT_DEP_SRC/src"
wf > "$GIT_DEP_SRC/pion.toml" <<'EOF'
[package]
name = "gdep"
version = "0.1.0"
EOF
wf > "$GIT_DEP_SRC/src/lib.pion" <<'EOF'
pub fn magic() -> Int { 77 }
EOF
git_fixture_init "$GIT_DEP_SRC"
git -C "$GIT_DEP_SRC" add .
git -c user.email=test@example.com -c user.name=Test -C "$GIT_DEP_SRC" commit -q -m "init"
DEP_REV="$(git -C "$GIT_DEP_SRC" rev-parse HEAD)"

REG_REPO="$TMP/reg_repo"
mkdir -p "$REG_REPO/index"
wf > "$REG_REPO/catalog.json" <<'EOF'
{
  "schema_version": 1,
  "packages": [
    {
      "name": "gdep",
      "version": "0.1.0",
      "summary": "local git test package",
      "keywords": ["test"],
      "deps": []
    }
  ]
}
EOF
wf > "$REG_REPO/index/gdep.toml" <<EOF
name = "gdep"
git = "file://$GIT_DEP_SRC"
rev = "$DEP_REV"
EOF
git_fixture_init "$REG_REPO"
git -C "$REG_REPO" add .
git -c user.email=test@example.com -c user.name=Test -C "$REG_REPO" commit -q -m "init registry"

APP_GIT="$TMP/app_git"
mkdir -p "$APP_GIT/src"
wf > "$APP_GIT/pion.toml" <<EOF
[package]
name = "app_git"
version = "0.1.0"

[dependencies]
gdep = { git = "file://$GIT_DEP_SRC", rev = "$DEP_REV" }
EOF
wf > "$APP_GIT/src/lib.pion" <<'EOF'
import "gdep"

pub fn get_val() -> Int {
  gdep::magic()
}
EOF
wf > "$APP_GIT/app_test.pion" <<'EOF'
test "uses_git_dep" {
  debug_assert(get_val() == 77, "magic")
}
EOF

CAS_A="$TMP/cas_a"
CAS_B="$TMP/cas_b"
nr_seed_ccver "$CAS_A"
nr_seed_ccver "$CAS_B"
DEP_CACHE="$TMP/dep_cache"
GIT_OVR="$TMP/git_override"
REG_OVR="$TMP/reg_override"

# Populate via PION_DEP_CACHE_DIR (must NOT create $CAS_A/git or $CAS_A/registry)
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" fetch --json "$APP_GIT" > "$TMP/fetch.json"
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" test --no-run --json "$APP_GIT" > "$TMP/app_git_a.json"
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" search --json --registry "file://$REG_REPO" gdep > "$TMP/search_a.json"

[ -d "$DEP_CACHE/git" ]
[ -d "$DEP_CACHE/registry" ]
[ ! -e "$CAS_A/git" ]
[ ! -e "$CAS_A/registry" ]

# cache stats reports exact decoupled paths
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" cache stats --json > "$TMP/stats_dep.json"

# `cache clear` (without --all) preserves PION_DEP_CACHE_DIR
PION_CACHE_DIR="$CAS_A" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" cache clear --json > "$TMP/clear_build.json"
[ -d "$DEP_CACHE/git" ]
[ -d "$DEP_CACHE/registry" ]

# Fresh empty PION_CACHE_DIR ($CAS_B) + same PION_DEP_CACHE_DIR builds --offline with zero git re-clone!
PION_CACHE_DIR="$CAS_B" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" test --offline --no-run --json "$APP_GIT" > "$TMP/app_git_b.json"
[ ! -e "$CAS_B/git" ]

# Specific overrides take precedence over PION_DEP_CACHE_DIR
PION_CACHE_DIR="$CAS_B" PION_DEP_CACHE_DIR="$DEP_CACHE" PION_GIT_CACHE_DIR="$GIT_OVR" PION_REGISTRY_CACHE_DIR="$REG_OVR" \
  "$PIONC" cache stats --json > "$TMP/stats_ovr.json"

# `cache prune --git-max-mb 0` prunes decoupled git checkouts cleanly
PION_CACHE_DIR="$CAS_B" PION_DEP_CACHE_DIR="$DEP_CACHE" PION_GIT_PRUNE_GRACE_MS=0 "$PIONC" cache prune --git-max-mb 0 --json > "$TMP/prune_dep.json"

python3 -S - "$TMP" "$DEP_CACHE" "$GIT_OVR" "$REG_OVR" <<'PYEOF'
import json, os, subprocess, sys
tmp, dep_cache, git_ovr, reg_ovr = sys.argv[1:5]
d = json.load(open(os.path.join(tmp, "stats_dep.json")))
dep = os.path.realpath(dep_cache)
assert d["ok"] is True, d
assert os.path.realpath(d["git_cache_dir"]) == os.path.join(dep, "git"), d
assert os.path.realpath(d["registry_cache_dir"]) == os.path.join(dep, "registry"), d
assert d["git"]["files"] > 0, d

d = json.load(open(os.path.join(tmp, "app_git_b.json")))
assert d["ok"] is True and len(d["binaries"]) == 1, d
assert subprocess.run([d["binaries"][0]["binary"], "0"]).returncode == 0

d = json.load(open(os.path.join(tmp, "stats_ovr.json")))
assert os.path.realpath(d["git_cache_dir"]) == os.path.realpath(git_ovr), d
assert os.path.realpath(d["registry_cache_dir"]) == os.path.realpath(reg_ovr), d

d = json.load(open(os.path.join(tmp, "prune_dep.json")))
assert d["ok"] is True and d["git_evicted"] >= 1 and d["git_after_bytes"] == 0, d
PYEOF

# `cache clear --all` clears decoupled dep cache too
PION_CACHE_DIR="$CAS_B" PION_DEP_CACHE_DIR="$DEP_CACHE" "$PIONC" cache clear --all --json > "$TMP/clear_all.json"
[ ! -e "$DEP_CACHE/git" ]
[ ! -e "$DEP_CACHE/registry" ]

# Legacy symlinked `$PION_CACHE_DIR/registry` and `git`: `cache stats` reports the
# symlink path (not external target), and `cache clear --all` unlinks ONLY the symlinks
# without deleting sentinel files in the external target directories.
CAS_LEG="$TMP/cas_legacy"
EXT_REG="$TMP/ext_reg_target"
EXT_GIT="$TMP/ext_git_target"
mkdir -p "$CAS_LEG" "$EXT_REG" "$EXT_GIT"
printf 'keep-reg\n' > "$EXT_REG/sentinel.txt"
printf 'keep-git\n' > "$EXT_GIT/sentinel.txt"
ln -s "$EXT_REG" "$CAS_LEG/registry"
ln -s "$EXT_GIT" "$CAS_LEG/git"
PION_CACHE_DIR="$CAS_LEG" "$PIONC" cache stats --json > "$TMP/stats_leg.json"
PION_CACHE_DIR="$CAS_LEG" "$PIONC" cache clear --all --json > "$TMP/clear_leg.json"
[ ! -L "$CAS_LEG/registry" ]
[ ! -e "$CAS_LEG/registry" ]
[ ! -L "$CAS_LEG/git" ]
[ ! -e "$CAS_LEG/git" ]
[ -f "$EXT_REG/sentinel.txt" ]
[ -f "$EXT_GIT/sentinel.txt" ]

# Shared custom `PION_GIT_CACHE_DIR` / `PION_REGISTRY_CACHE_DIR` with unrelated user files
# BOTH at root AND inside generic subdir names (`checkouts/`, `repos/`, `<hash>.git.bak`):
# `cache clear --all` deletes only Pion-owned entries while preserving all unrelated files,
# and works natively even without external `rm`/`chmod` in PATH.
SHARED_GIT="$TMP/shared_git"
SHARED_REG="$TMP/shared_reg"
mkdir -p "$SHARED_GIT/user_notes" "$SHARED_GIT/checkouts/other_tool" "$SHARED_GIT/repos/user_repo" "$SHARED_REG/user_notes"
printf 'user-git\n' > "$SHARED_GIT/user_notes/keep.txt"
printf 'other-co\n' > "$SHARED_GIT/checkouts/other_tool/keep.txt"
printf 'user-repo\n' > "$SHARED_GIT/repos/user_repo/keep.txt"
printf 'user-reg\n' > "$SHARED_REG/user_notes/keep.txt"
FAKE_BAK="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.git.bak"
printf 'user-bak\n' > "$SHARED_REG/$FAKE_BAK"
CAS_SH="$TMP/cas_shared_ovr"
PION_CACHE_DIR="$CAS_SH" PION_GIT_CACHE_DIR="$SHARED_GIT" PION_REGISTRY_CACHE_DIR="$SHARED_REG" "$PIONC" fetch --json "$APP_GIT" > "$TMP/fetch_sh.json"
PION_CACHE_DIR="$CAS_SH" PION_GIT_CACHE_DIR="$SHARED_GIT" PION_REGISTRY_CACHE_DIR="$SHARED_REG" "$PIONC" search --json --registry "file://$REG_REPO" gdep > "$TMP/search_sh.json"
[ -d "$SHARED_GIT/checkouts/$DEP_REV" ]
[ -n "$(find "$SHARED_REG" -maxdepth 1 -name '*.git' -print)" ]
PATH="$NO_NODE_DIR" PION_CACHE_DIR="$CAS_SH" PION_GIT_CACHE_DIR="$SHARED_GIT" PION_REGISTRY_CACHE_DIR="$SHARED_REG" "$PIONC" cache clear --all --json > "$TMP/clear_sh.json"
[ ! -e "$SHARED_GIT/checkouts/$DEP_REV" ]
[ ! -e "$SHARED_GIT/repos-v2" ]
[ -z "$(find "$SHARED_REG" -maxdepth 1 -name '*.git' -print)" ]
[ -f "$SHARED_GIT/user_notes/keep.txt" ]
[ -f "$SHARED_GIT/checkouts/other_tool/keep.txt" ]
[ -f "$SHARED_GIT/repos/user_repo/keep.txt" ]
[ -f "$SHARED_REG/user_notes/keep.txt" ]
[ -f "$SHARED_REG/$FAKE_BAK" ]

# `cache clear --all` right after `fetch` (WITHOUT `prune` first!) must also remove `.used` files
# and empty the decoupled git cache dir cleanly.
CAS_DIRECT_CLR="$TMP/cas_direct_clr"
DEP_DIRECT_CLR="$TMP/dep_direct_clr"
PION_CACHE_DIR="$CAS_DIRECT_CLR" PION_DEP_CACHE_DIR="$DEP_DIRECT_CLR" "$PIONC" fetch --json "$APP_GIT" > "$TMP/fetch_direct.json"
PION_CACHE_DIR="$CAS_DIRECT_CLR" PION_DEP_CACHE_DIR="$DEP_DIRECT_CLR" "$PIONC" cache clear --all --json > "$TMP/clear_direct.json"
[ ! -e "$DEP_DIRECT_CLR/git" ]

# Shared `PION_GIT_CACHE_DIR` with symlink + `..`: OS resolves symlink BEFORE `..`!
# `left/link -> right/deep`, so `left/link/..` resolves to `right`, NOT `left`.
SD_LEFT="$TMP/sd_left"
SD_RIGHT="$TMP/sd_right"
FAKE_REV="1111111111111111111111111111111111111111"
mkdir -p "$SD_LEFT/git/checkouts" "$SD_RIGHT/deep" "$SD_RIGHT/git/checkouts"
ln -s "$SD_RIGHT/deep" "$SD_LEFT/link"
fill_bytes L 17 "$SD_LEFT/git/checkouts/$FAKE_REV.ro"
fill_bytes R 31 "$SD_RIGHT/git/checkouts/$FAKE_REV.ro"
CAS_SD="$TMP/cas_sd"
PION_CACHE_DIR="$CAS_SD" PION_DEP_CACHE_DIR="$SD_LEFT/link/.." "$PIONC" cache stats --json > "$TMP/stats_sd.json"
PION_CACHE_DIR="$CAS_SD" PION_DEP_CACHE_DIR="$SD_LEFT/link/.." "$PIONC" cache clear --all --json > "$TMP/clear_sd.json"
[ -f "$SD_LEFT/git/checkouts/$FAKE_REV.ro" ]
[ ! -e "$SD_RIGHT/git/checkouts/$FAKE_REV.ro" ]

# POSIX directory names containing or ENDING WITH a literal backslash must
# clear cleanly, and a git cache root ending in `\` must report & clear cleanly!
BS_GIT="$TMP/bs_git"
CAS_BS="$TMP/cas_bs"
mkdir -p "$BS_GIT/checkouts/$FAKE_REV/sub\\dir" "$BS_GIT/checkouts/$FAKE_REV/trail\\" "$CAS_BS"
printf 'bs-asset\n' > "$BS_GIT/checkouts/$FAKE_REV/sub\\dir/asset.txt"
printf 'trail-asset\n' > "$BS_GIT/checkouts/$FAKE_REV/trail\\/leaf.txt"
PION_CACHE_DIR="$CAS_BS" PION_GIT_CACHE_DIR="$BS_GIT" "$PIONC" cache clear --all --json > "$TMP/clear_bs.json"
[ ! -e "$BS_GIT" ]

BS_ROOT="$TMP/bs_root\\"
CAS_BSR="$TMP/cas_bsr"
mkdir -p "$BS_ROOT/checkouts" "$CAS_BSR"
fill_bytes T 29 "$BS_ROOT/checkouts/$FAKE_REV.ro"
PION_CACHE_DIR="$CAS_BSR" PION_GIT_CACHE_DIR="$BS_ROOT" "$PIONC" cache stats --json > "$TMP/stats_bsr.json"
PION_CACHE_DIR="$CAS_BSR" PION_GIT_CACHE_DIR="$BS_ROOT" "$PIONC" cache clear --all --json > "$TMP/clear_bsr.json"
[ ! -e "$BS_ROOT" ]

# Trailing `/.` on a root symlink (`alias/../leaf/.`) must NOT follow `leaf`,
# and an ELOOP ancestor (`eloop/a/../b`) must fail instead of lexically folding!
DOT_OUT="$TMP/dot_outside"
DOT_BASE="$TMP/dot_base"
mkdir -p "$DOT_OUT/checkouts" "$DOT_BASE/alias"
fill_bytes O 31 "$DOT_OUT/checkouts/$FAKE_REV.ro"
ln -s "$DOT_OUT" "$DOT_BASE/leaf"
CAS_DOT="$TMP/cas_dot"
PION_CACHE_DIR="$CAS_DOT" PION_GIT_CACHE_DIR="$DOT_BASE/alias/../leaf/." "$PIONC" cache stats --json > "$TMP/stats_dot.json"
PION_CACHE_DIR="$CAS_DOT" PION_GIT_CACHE_DIR="$DOT_BASE/alias/../leaf/." "$PIONC" cache clear --all --json > "$TMP/clear_dot.json"
[ ! -L "$DOT_BASE/leaf" ]
[ -f "$DOT_OUT/checkouts/$FAKE_REV.ro" ]

ELOOP_DIR="$TMP/eloop_dir"
mkdir -p "$ELOOP_DIR/real_b/checkouts"
ln -s "$ELOOP_DIR/b" "$ELOOP_DIR/a"
ln -s "$ELOOP_DIR/a" "$ELOOP_DIR/b"
fill_bytes E 17 "$ELOOP_DIR/real_b/checkouts/$FAKE_REV.ro"
CAS_ELOOP="$TMP/cas_eloop"
if PION_CACHE_DIR="$CAS_ELOOP" PION_GIT_CACHE_DIR="$ELOOP_DIR/a/../real_b" "$PIONC" cache stats --json > "$TMP/stats_eloop.json" 2>&1; then
  echo "FAIL: ELOOP git cache root unexpectedly succeeded in cache stats" >&2
  exit 1
fi
if PION_CACHE_DIR="$CAS_ELOOP" PION_GIT_CACHE_DIR="$ELOOP_DIR/a/../real_b" "$PIONC" cache clear --all --json > "$TMP/clear_eloop.json" 2>&1; then
  echo "FAIL: ELOOP git cache root unexpectedly succeeded in cache clear --all" >&2
  exit 1
fi
[ -f "$ELOOP_DIR/real_b/checkouts/$FAKE_REV.ro" ]

# Non-existent, regular-file `..` ancestors (`absent/../git`, `regfile/../git`),
# and direct regular-file roots (`regfile`) must fail consistently across fetch,
# cache stats, cache prune (WITHOUT evicting existing CAS entries!), and cache clear --all!
BAD_PAR="$TMP/bad_parent"
mkdir -p "$BAD_PAR"
printf 'not-a-dir\n' > "$BAD_PAR/regfile"
CAS_BAD="$TMP/cas_bad"
# Populate a CAS entry first so we verify `cache prune` does NOT evict CAS before rejecting bad git root.
PION_CACHE_DIR="$CAS_BAD" "$PIONC" test --no-run --json "$WS/pkg_a" > "$TMP/bad_seed.json"
SEED_BIN="$(json_first_binary "$TMP/bad_seed.json")"
[ -f "$SEED_BIN" ]
for BAD_ROOT in "$BAD_PAR/absent/../git" "$BAD_PAR/regfile/../git" "$BAD_PAR/regfile"; do
  if PION_CACHE_DIR="$CAS_BAD" PION_GIT_CACHE_DIR="$BAD_ROOT" "$PIONC" fetch --json "$APP_GIT" > "$TMP/bad_fetch.json" 2>&1; then
    echo "FAIL: fetch unexpectedly succeeded for invalid git cache root $BAD_ROOT" >&2
    exit 1
  fi
  if PION_CACHE_DIR="$CAS_BAD" PION_GIT_CACHE_DIR="$BAD_ROOT" "$PIONC" cache stats --json > "$TMP/bad_stats.json" 2>&1; then
    echo "FAIL: cache stats unexpectedly succeeded for invalid git cache root $BAD_ROOT" >&2
    exit 1
  fi
  if PION_CACHE_DIR="$CAS_BAD" PION_CACHE_MAX_KB=1 PION_GIT_CACHE_DIR="$BAD_ROOT" "$PIONC" cache prune --json > "$TMP/bad_prune.json" 2>&1; then
    echo "FAIL: cache prune unexpectedly succeeded for invalid git cache root $BAD_ROOT" >&2
    exit 1
  fi
  [ -f "$SEED_BIN" ]
  if PION_CACHE_DIR="$CAS_BAD" PION_GIT_CACHE_DIR="$BAD_ROOT" "$PIONC" cache clear --all --json > "$TMP/bad_clear.json" 2>&1; then
    echo "FAIL: cache clear --all unexpectedly succeeded for invalid git cache root $BAD_ROOT" >&2
    exit 1
  fi
done
[ ! -e "$BAD_PAR/git" ]

# Local package located inside a shared `PION_GIT_CACHE_DIR` (e.g. `shared/worktrees/local_pkg`)
# must still be classified as `"source":"path"` by `fetch --json` and tested by `test --deps`!
SHARED_ROOT="$TMP/shared_git_and_wt"
LOCAL_FAIL_PKG="$SHARED_ROOT/worktrees/local_pkg"
mkdir -p "$LOCAL_FAIL_PKG/src"
wf > "$LOCAL_FAIL_PKG/pion.toml" <<'EOF'
[package]
name = "local_pkg"
version = "0.1.0"
EOF
echo 'pub fn one() -> Int { 1 }' > "$LOCAL_FAIL_PKG/src/lib.pion"
echo 'test "intentional_fail" { debug_assert(one() == 2, "must_run") }' > "$LOCAL_FAIL_PKG/local_test.pion"
CAS_SHL="$TMP/cas_shl"
nr_seed_ccver "$CAS_SHL"
PION_CACHE_DIR="$CAS_SHL" PION_GIT_CACHE_DIR="$SHARED_ROOT" "$PIONC" fetch --json "$LOCAL_FAIL_PKG" > "$TMP/shl_fetch.json"
if PION_CACHE_DIR="$CAS_SHL" PION_GIT_CACHE_DIR="$SHARED_ROOT" "$PIONC" test --deps --json "$LOCAL_FAIL_PKG" > "$TMP/shl_test.json" 2>"$TMP/shl_test.err"; then
  echo "FAIL: test --deps silently skipped local_pkg inside shared PION_GIT_CACHE_DIR" >&2
  exit 1
fi

# Local package with `[dev-dependencies]` placed under `shared/checkouts/other_tool/app`
# must still load its dev-dependencies (`helper`), and `pins/team.pin/` (non-Pion subdir)
# must NOT be counted by `cache stats` or deleted by `cache clear --all` while real Pion
# `<pid>_<ts>_<seq>.pin` leaf files ARE counted and cleared!
DEV_HELPER="$SHARED_ROOT/checkouts/other_tool/helper"
DEV_APP="$SHARED_ROOT/checkouts/other_tool/app"
mkdir -p "$DEV_HELPER/src" "$DEV_APP/src" "$SHARED_ROOT/pins/team.pin"
wf > "$DEV_HELPER/pion.toml" <<'EOF'
[package]
name = "dev_helper"
version = "0.1.0"
EOF
echo 'pub fn magic() -> Int { 99 }' > "$DEV_HELPER/src/lib.pion"
wf > "$DEV_APP/pion.toml" <<'EOF'
[package]
name = "dev_app"
version = "0.1.0"

[dev-dependencies]
dev_helper = { path = "../helper" }
EOF
echo 'pub fn ok() -> Int { 1 }' > "$DEV_APP/src/lib.pion"
printf 'import "dev_helper"\ntest "uses_dev_dep" { debug_assert(dev_helper::magic() == 99, "magic") }\n' > "$DEV_APP/dev_test.pion"
PION_CACHE_DIR="$CAS_SHL" PION_GIT_CACHE_DIR="$SHARED_ROOT" "$PIONC" fetch --json "$DEV_APP" > "$TMP/dev_fetch.json"
PION_CACHE_DIR="$CAS_SHL" PION_GIT_CACHE_DIR="$SHARED_ROOT" "$PIONC" test --deps --json "$DEV_APP" > "$TMP/dev_test.json"
fill_bytes K 37 "$SHARED_ROOT/pins/team.pin/keep.txt"
fill_bytes P 19 "$SHARED_ROOT/pins/1234_5678_9.pin"
PION_CACHE_DIR="$CAS_SHL" PION_GIT_CACHE_DIR="$SHARED_ROOT" "$PIONC" cache stats --json > "$TMP/pins_stats.json"
PION_CACHE_DIR="$CAS_SHL" PION_GIT_CACHE_DIR="$SHARED_ROOT" "$PIONC" cache clear --all --json > "$TMP/pins_clear.json"
[ -f "$SHARED_ROOT/pins/team.pin/keep.txt" ]
[ ! -e "$SHARED_ROOT/pins/1234_5678_9.pin" ]
python3 -S - "$TMP" "$CAS_LEG" "$EXT_REG" "$EXT_GIT" "$SD_RIGHT" <<'PYEOF'
import json, os, sys
tmp, cas_leg, ext_reg, ext_git, sd_right = sys.argv[1:6]
def load(name):
    return json.load(open(os.path.join(tmp, name)))

d = load("stats_leg.json")
ext_reg_r = os.path.realpath(ext_reg)
ext_git_r = os.path.realpath(ext_git)
assert d["ok"] is True, d
assert d["registry_cache_dir"] == os.path.join(cas_leg, "registry"), d
assert d["git_cache_dir"] == os.path.join(cas_leg, "git"), d
assert d["registry_cache_dir"] != ext_reg_r and d["git_cache_dir"] != ext_git_r, d

d = load("stats_sd.json")
want_git = os.path.join(os.path.realpath(sd_right), "git")
assert d["ok"] is True, d
assert os.path.realpath(d["git_cache_dir"]) == want_git, (d["git_cache_dir"], want_git)
assert d["git"]["bytes"] == 31, d

d = load("clear_bs.json")
assert d["ok"] is True and d["removed_files"] >= 2, d

d = load("stats_bsr.json")
assert d["ok"] is True and d["git"]["bytes"] == 29, d

d = load("stats_dot.json")
assert d["ok"] is True and d["git"]["bytes"] == 0, d

d = load("shl_fetch.json")
assert d["ok"] is True, d
by_name = {p["name"]: p for p in d["packages"]}
assert by_name["local_pkg"]["source"] == "path", by_name

d = load("shl_test.json")
assert d.get("ok") is False and d.get("failed") == 1 and d.get("packages") == ["local_pkg"], d

d = load("dev_fetch.json")
assert d["ok"] is True, d
by_name = {p["name"]: p["source"] for p in d["packages"]}
assert by_name == {"dev_app": "path", "dev_helper": "path"}, by_name

d = load("dev_test.json")
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d

d = load("pins_stats.json")
assert d["ok"] is True and d["git"]["files"] == 1 and d["git"]["bytes"] == 19, d
PYEOF

# Shared `PION_GIT_CACHE_DIR` containing an explicit workspace must NOT hijack its
# member's path dependency (`choice = { path = "../vendor/choice" }`, returning 1)
# onto another workspace member named `choice` (returning 42); both isolated and
# shared git cache roots must build identically and output `1`.
SH_PROJ="$SHARED_ROOT/worktrees/project"
SH_VENDOR="$SHARED_ROOT/worktrees/vendor/choice"
mkdir -p "$SH_PROJ/consumer/src" "$SH_PROJ/choice/src" "$SH_VENDOR/src"
wf > "$SH_PROJ/pion.toml" <<'EOF'
[workspace]
members = ["consumer", "choice"]
EOF
wf > "$SH_PROJ/choice/pion.toml" <<'EOF'
[package]
name = "choice"
version = "0.1.0"
EOF
echo 'pub fn pick() -> Int { 42 }' > "$SH_PROJ/choice/src/lib.pion"
wf > "$SH_VENDOR/pion.toml" <<'EOF'
[package]
name = "choice"
version = "0.1.0"
EOF
echo 'pub fn pick() -> Int { 1 }' > "$SH_VENDOR/src/lib.pion"
wf > "$SH_PROJ/consumer/pion.toml" <<'EOF'
[package]
name = "consumer"
version = "0.1.0"

[dependencies]
choice = { path = "../../vendor/choice" }
EOF
wf > "$SH_PROJ/consumer/src/main.pion" <<'EOF'
import "choice"
pub fn main(world : World) -> Int {
  io_println(world, choice::pick().to_string())
  0
}
EOF
CAS_ISO_P="$TMP/cas_iso_proj"
CAS_SH_P="$TMP/cas_sh_proj"
nr_seed_ccver "$CAS_ISO_P"
nr_seed_ccver "$CAS_SH_P"
PION_CACHE_DIR="$CAS_ISO_P" PION_GIT_CACHE_DIR="$TMP/iso_git_proj" "$PIONC" build "$SH_PROJ/consumer" -o "$TMP/cons_iso"
PION_CACHE_DIR="$CAS_SH_P" PION_GIT_CACHE_DIR="$SHARED_ROOT" "$PIONC" build "$SH_PROJ/consumer" -o "$TMP/cons_sh"
[ "$("$TMP/cons_iso")" = "1" ]
[ "$("$TMP/cons_sh")" = "1" ]

# Consumer workspace OUTSIDE `shared` depending by explicit `path` on a second
# workspace INSIDE `shared/worktrees/lib-ws/consumer` must ALSO produce `1`
# (identical between isolated git root and `PION_GIT_CACHE_DIR=shared`).
OUT_CLIENT="$TMP/client_ws_out"
LIB_WS_IN="$SHARED_ROOT/worktrees/lib_ws"
mkdir -p "$OUT_CLIENT/app/src" "$OUT_CLIENT/choice/src" "$LIB_WS_IN/consumer/src" "$LIB_WS_IN/vendor/choice/src"
wf > "$OUT_CLIENT/pion.toml" <<'EOF'
[workspace]
members = ["app", "choice"]
EOF
wf > "$OUT_CLIENT/choice/pion.toml" <<'EOF'
[package]
name = "choice"
version = "0.1.0"
EOF
echo 'pub fn pick() -> Int { 42 }' > "$OUT_CLIENT/choice/src/lib.pion"
wf > "$LIB_WS_IN/pion.toml" <<'EOF'
[workspace]
members = ["consumer", "vendor/choice"]
EOF
wf > "$LIB_WS_IN/vendor/choice/pion.toml" <<'EOF'
[package]
name = "choice"
version = "0.1.0"
EOF
echo 'pub fn pick() -> Int { 1 }' > "$LIB_WS_IN/vendor/choice/src/lib.pion"
wf > "$LIB_WS_IN/consumer/pion.toml" <<'EOF'
[package]
name = "lib_consumer"
version = "0.1.0"

[dependencies]
choice = { path = "../vendor/choice" }
EOF
wf > "$LIB_WS_IN/consumer/src/lib.pion" <<'EOF'
import "choice"
pub fn get_pick() -> Int { choice::pick() }
EOF
wf > "$OUT_CLIENT/app/pion.toml" <<EOF
[package]
name = "client_app"
version = "0.1.0"

[dependencies]
lib_consumer = { path = "$LIB_WS_IN/consumer" }
EOF
wf > "$OUT_CLIENT/app/src/main.pion" <<'EOF'
import "lib_consumer"
pub fn main(world : World) -> Int {
  io_println(world, lib_consumer::get_pick().to_string())
  0
}
EOF
nr_seed_ccver "$TMP/cas_xws_iso"
nr_seed_ccver "$TMP/cas_xws_sh"
PION_CACHE_DIR="$TMP/cas_xws_iso" PION_GIT_CACHE_DIR="$TMP/iso_git_xws" "$PIONC" build "$OUT_CLIENT/app" -o "$TMP/xws_iso"
PION_CACHE_DIR="$TMP/cas_xws_sh" PION_GIT_CACHE_DIR="$SHARED_ROOT" "$PIONC" build "$OUT_CLIENT/app" -o "$TMP/xws_sh"
[ "$("$TMP/xws_iso")" = "1" ]
[ "$("$TMP/xws_sh")" = "1" ]
}

link_inputs() {
# `[link.test]` with `search_paths` + `libs` (external static archive `libpayload.a`):
# 1) Updating `lib/libpayload.a` from returning 7 to returning 8 must invalidate
#    warm CAS (`testmeta` and `testbin`) so `test --no-run -o` exports a fresh
#    binary whose assertion fails rather than replaying the stale 7-returning binary.
# 2) Exporting `-o lib/libpayload.a` (overlapping the linked archive) must be
#    refused without overwriting `lib/libpayload.a`.
LIB_PKG="$TMP/link_archive_pkg"
mkdir -p "$LIB_PKG/src" "$LIB_PKG/lib"
wf > "$LIB_PKG/pion.toml" <<'EOF'
[package]
name = "link_archive_pkg"
version = "0.1.0"

[link.test]
search_paths = ["lib"]
libs = ["payload"]
EOF
echo 'pub fn ok() -> Int { 1 }' > "$LIB_PKG/src/lib.pion"
wf > "$LIB_PKG/archive_test.pion" <<'EOF'
extern "C" fn payload_val() -> Int

test "payload_is_7" {
  debug_assert(unsafe { payload_val() } == 7, "expected 7")
}
EOF
ar rcs "$LIB_PKG/lib/libpayload.a" "$PAYLOAD_DIR/payload7.o"
CAS_LIB="$TMP/cas_link_archive"
nr_seed_ccver "$CAS_LIB"
PION_CACHE_DIR="$CAS_LIB" "$PIONC" test --no-run -o "$TMP/arch_bin_v1" "$LIB_PKG" > /dev/null
"$TMP/arch_bin_v1" 0 > /dev/null
# Refuses to overwrite existing archive `lib/libpayload.a`!
cp "$LIB_PKG/lib/libpayload.a" "$TMP/libpayload.a.orig"
if PION_CACHE_DIR="$CAS_LIB" "$PIONC" test --no-run -o "$LIB_PKG/lib/libpayload.a" "$LIB_PKG" > /dev/null 2>&1; then
  echo "FAIL: test --no-run -o unexpectedly overwrote linked static archive lib/libpayload.a" >&2
  exit 1
fi
cmp -s "$TMP/libpayload.a.orig" "$LIB_PKG/lib/libpayload.a"
# Rebuild archive returning 8 and verify warm CAS re-links fresh binary that FAILS!
rm -f "$LIB_PKG/lib/libpayload.a"
ar rcs "$LIB_PKG/lib/libpayload.a" "$PAYLOAD_DIR/payload8.o"
PION_CACHE_DIR="$CAS_LIB" "$PIONC" test --no-run -o "$TMP/arch_bin_v2" "$LIB_PKG" > /dev/null
if "$TMP/arch_bin_v2" 0 > /dev/null 2>&1; then
  echo "FAIL: warm CAS test --no-run -o exported stale binary after libpayload.a changed 7 -> 8" >&2
  exit 1
fi

# Uncacheable test binaries (`[link.test] search_paths`) must NOT accumulate duplicates in shared CAS:
# (a) 8 ordinary `pionc test --json` runs leave 0 executable files in `testbin/` (only `.o`);
# (b) `pionc test --no-run -o` leaves 0 `uctmp_*` files in `testbin/`;
# (c) 4 `pionc test --no-run --json` runs (no `-o`) deduplicate by content SHA-256 to 1 `uc_*` file.
UC_PKG="$TMP/uc_dedup_pkg"
mkdir -p "$UC_PKG/src" "$UC_PKG/vendor"
wf > "$UC_PKG/pion.toml" <<'EOF'
[package]
name = "uc_dedup_pkg"
version = "0.1.0"

[link.test]
search_paths = ["vendor"]
EOF
echo 'pub fn ok() -> Int { 1 }' > "$UC_PKG/src/lib.pion"
echo 'test "uc_ok" { debug_assert(ok() == 1, "uc_ok") }' > "$UC_PKG/uc_test.pion"
CAS_UC="$TMP/cas_uc_dedup"
nr_seed_ccver "$CAS_UC"
for _i in 1 2 3 4 5 6 7 8; do
  PION_CACHE_DIR="$CAS_UC" "$PIONC" test --json "$UC_PKG" > /dev/null
done
assert_no_uc_bins "$CAS_UC/testbin"
PION_CACHE_DIR="$CAS_UC" "$PIONC" test --no-run -o "$TMP/uc_out_bin" "$UC_PKG" > /dev/null
"$TMP/uc_out_bin" 0 > /dev/null
assert_no_uc_bins "$CAS_UC/testbin"
for _i in 1 2 3 4; do
  PION_CACHE_DIR="$CAS_UC" "$PIONC" test --no-run --json "$UC_PKG" > "$TMP/uc_norun.json"
done

# Restoring `uc_<sha>` into a fresh CAS with mode 0664 (non-executable) must NOT be returned
# as-is: `test --no-run --json` must atomically replace it with an executable binary (`X_OK=True`).
# And an unindexed aged `uc_<sha>` in `testbin/` must be reaped by `cache prune --json`.
python3 -S - "$CAS_UC/testbin" "$TMP/uc_norun.json" "$PIONC" "$UC_PKG" "$TMP" <<'PYEOF'
import hashlib, json, os, shutil, subprocess, sys, time
tb, jpath, pionc, uc_pkg, tmp = sys.argv[1:6]
d = json.load(open(jpath))
assert d["ok"] is True and len(d["binaries"]) == 1, d
orig_bin = d["binaries"][0]["binary"]
base = os.path.basename(orig_bin)
assert os.path.isfile(orig_bin) and base.startswith("uc_"), orig_bin
bins = [f for f in os.listdir(tb) if not f.endswith(".o")]
assert len(bins) == 1 and bins[0] == base, f"expected 1 deduplicated uc_ binary, got {bins}"
# (1) 0664 non-executable restore in fresh CAS -> repaired to executable and runs cleanly
cas_0664 = os.path.join(tmp, "cas_uc_0664")
os.makedirs(os.path.join(cas_0664, "testbin"), exist_ok=True)
_seed = os.environ.get("PION_E2E_CCVER_SEED", "")
if _seed and os.path.isdir(_seed):
    _dst = os.path.join(cas_0664, "ccver")
    os.makedirs(_dst, exist_ok=True)
    for _fn in os.listdir(_seed):
        _sp, _dp = os.path.join(_seed, _fn), os.path.join(_dst, _fn)
        if os.path.isfile(_sp) and not os.path.exists(_dp):
            try: os.link(_sp, _dp)
            except OSError: shutil.copy2(_sp, _dp)
planted = os.path.join(cas_0664, "testbin", base)
shutil.copyfile(orig_bin, planted)
os.chmod(planted, 0o664)
assert not os.access(planted, os.X_OK), "setup failed: expected 0664 non-exec"
env1 = dict(os.environ, PION_CACHE_DIR=cas_0664)
out1 = subprocess.check_output([pionc, "test", "--no-run", "--json", uc_pkg], env=env1, text=True)
d1 = json.loads(out1)
assert d1["ok"] is True and len(d1["binaries"]) == 1, d1
got_bin = d1["binaries"][0]["binary"]
assert os.access(got_bin, os.X_OK), f"returned non-executable dedup binary: {got_bin}"
expected_sha = os.path.basename(got_bin)[3:]
actual_sha = hashlib.sha256(open(got_bin, "rb").read()).hexdigest()
assert actual_sha == expected_sha, f"digest mismatch: {actual_sha} != {expected_sha}"
subprocess.run([got_bin, "0"], check=True, stdout=subprocess.DEVNULL)
# (2) Unindexed aged `uc_<sha>` in empty CAS -> adopted into the index, then LRU-evicted by `cache prune --json`
cas_orp = os.path.join(tmp, "cas_uc_orphan")
os.makedirs(os.path.join(cas_orp, "testbin"), exist_ok=True)
orphan = os.path.join(cas_orp, "testbin", base)
shutil.copyfile(orig_bin, orphan)
old = time.time() - 3600
os.utime(orphan, (old, old))
env2 = dict(os.environ, PION_CACHE_DIR=cas_orp, PION_CACHE_MAX_KB="1")
out2 = subprocess.check_output([pionc, "cache", "prune", "--json"], env=env2, text=True)
d2 = json.loads(out2)
assert d2["ok"] is True and d2["evicted"] >= 1, d2
assert not os.path.exists(orphan), f"aged unindexed uc_ binary escaped adoption + LRU eviction: {orphan}"
PYEOF

# Plain relocatable `[link.test] objects` are cache-eligible by content SHA-256 (no host path):
# warm CAS still misses and re-links when content changes (`7 -> 8`), protects declared
# `objects` from `-o` overlap, and allows repeatedly updating the caller's own `-o` path.
OBJ_PKG="$TMP/plain_obj_pkg"
mkdir -p "$OBJ_PKG/src" "$OBJ_PKG/lib"
wf > "$OBJ_PKG/pion.toml" <<'EOF'
[package]
name = "plain_obj_pkg"
version = "0.1.0"

[link.test]
objects = ["lib/bridge.o"]
EOF
echo 'pub fn ok() -> Int { 1 }' > "$OBJ_PKG/src/lib.pion"
wf > "$OBJ_PKG/obj_test.pion" <<'EOF'
extern "C" fn payload_val() -> Int
test "obj_is_7" { debug_assert(unsafe { payload_val() } == 7, "expected 7") }
EOF
cp "$PAYLOAD_DIR/payload7.o" "$OBJ_PKG/lib/bridge.o"
CAS_OBJ="$TMP/cas_plain_obj"
nr_seed_ccver "$CAS_OBJ"
if PION_CACHE_DIR="$CAS_OBJ" "$PIONC" test --no-run -o "$OBJ_PKG/lib/bridge.o" "$OBJ_PKG" > /dev/null 2>&1; then
  echo "FAIL: test --no-run -o unexpectedly overwrote declared [link.test] object lib/bridge.o" >&2
  exit 1
fi
cmp -s "$PAYLOAD_DIR/payload7.o" "$OBJ_PKG/lib/bridge.o"
PION_CACHE_DIR="$CAS_OBJ" "$PIONC" test --no-run -o "$TMP/obj_new_out" "$OBJ_PKG" > /dev/null
"$TMP/obj_new_out" 0 > /dev/null
cp "$PAYLOAD_DIR/payload8.o" "$OBJ_PKG/lib/bridge.o"
PION_CACHE_DIR="$CAS_OBJ" "$PIONC" test --no-run -o "$TMP/obj_new_out_v2" "$OBJ_PKG" > /dev/null
if "$TMP/obj_new_out_v2" 0 > /dev/null 2>&1; then
  echo "FAIL: warm CAS test --no-run -o served stale binary after lib/bridge.o changed (7 -> 8)" >&2
  exit 1
fi
# When clang + ld.lld are available on Linux, also verify `.deplibs` (`#pragma comment(lib, ...)`)
# inside a plain ET_REL object re-links on warm CAS when the referenced static library changes.
if [ "$(uname -s)" = "Linux" ] && command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1; then
  DEP_PKG="$TMP/deplibs_pkg"
  mkdir -p "$DEP_PKG/src" "$DEP_PKG/lib"
  wf > "$DEP_PKG/pion.toml" <<'EOF'
[package]
name = "deplibs_pkg"
version = "0.1.0"

[link.test]
objects = ["lib/bridge.o"]
flags = ["-fuse-ld=lld"]
EOF
  echo 'pub fn ok() -> Int { 1 }' > "$DEP_PKG/src/lib.pion"
  wf > "$DEP_PKG/dep_test.pion" <<'EOF'
extern "C" fn payload_val() -> Int
test "deplibs_is_7" { debug_assert(unsafe { payload_val() } == 7, "expected 7") }
EOF
  ar rcs "$DEP_PKG/lib/payload.a" "$PAYLOAD_DIR/payload7.o"
  printf '#pragma comment(lib, "%s/lib/payload.a")\nint bridge_anchor(void) { return 0; }\n' "$DEP_PKG" > "$TMP/bridge.c"
  if clang -c "$TMP/bridge.c" -o "$DEP_PKG/lib/bridge.o" > /dev/null 2>&1; then
    CAS_DEP="$TMP/cas_deplibs"
    nr_seed_ccver "$CAS_DEP"
    PION_CACHE_DIR="$CAS_DEP" "$PIONC" test --no-run -o "$TMP/dep_bin_v1" "$DEP_PKG" > /dev/null
    "$TMP/dep_bin_v1" 0 > /dev/null
    rm -f "$DEP_PKG/lib/payload.a"
    ar rcs "$DEP_PKG/lib/payload.a" "$PAYLOAD_DIR/payload8.o"
    PION_CACHE_DIR="$CAS_DEP" "$PIONC" test --no-run -o "$TMP/dep_bin_v2" "$DEP_PKG" > /dev/null
    if "$TMP/dep_bin_v2" 0 > /dev/null 2>&1; then
      echo "FAIL: warm CAS exported stale binary after .deplibs payload.a changed 7 -> 8" >&2
      exit 1
    fi
  fi
fi

# `[link.test] objects` containing indirect linker inputs (GNU thin archive `!<thin>\n` or
# GNU ld `INPUT(...)` script) must be rejected by `drv_bin_cache_eligible`: warm CAS must
# rebuild when member `.o` changes (`7 -> 8`), and `-o member.o` must be refused untouched.
# Note: BSD/macOS `ar -T` truncates member names and still emits `!<arch>\n`, so verify
# the probe actually produced a GNU `!<thin>\n` header.
if ar crsT "$TMP/probe_thin.a" "$PAYLOAD_DIR/payload7.o" > /dev/null 2>&1 &&
   [ "$(head -c 7 "$TMP/probe_thin.a" 2>/dev/null || true)" = "!<thin>" ]; then
  rm -f "$TMP/probe_thin.a"
  THIN_PKG="$TMP/thin_obj_pkg"
  mkdir -p "$THIN_PKG/src" "$THIN_PKG/lib"
  wf > "$THIN_PKG/pion.toml" <<'EOF'
[package]
name = "thin_obj_pkg"
version = "0.1.0"

[link.test]
objects = ["lib/libpayload.a"]
EOF
  echo 'pub fn ok() -> Int { 1 }' > "$THIN_PKG/src/lib.pion"
  wf > "$THIN_PKG/thin_test.pion" <<'EOF'
extern "C" fn payload_val() -> Int
test "thin_is_7" { debug_assert(unsafe { payload_val() } == 7, "expected 7") }
EOF
  cp "$PAYLOAD_DIR/payload7.o" "$THIN_PKG/lib/member.o"
  ar crsT "$THIN_PKG/lib/libpayload.a" "$THIN_PKG/lib/member.o"
  CAS_THIN="$TMP/cas_thin_obj"
  nr_seed_ccver "$CAS_THIN"
  PION_CACHE_DIR="$CAS_THIN" "$PIONC" test --no-run -o "$TMP/thin_bin_v1" "$THIN_PKG" > /dev/null
  "$TMP/thin_bin_v1" 0 > /dev/null
  cp "$THIN_PKG/lib/member.o" "$TMP/thin_member.orig"
  if PION_CACHE_DIR="$CAS_THIN" "$PIONC" test --no-run -o "$THIN_PKG/lib/member.o" "$THIN_PKG" > /dev/null 2>&1; then
    echo "FAIL: test --no-run -o overwrote member.o referenced by GNU thin archive" >&2
    exit 1
  fi
  cmp -s "$TMP/thin_member.orig" "$THIN_PKG/lib/member.o"
  cp "$PAYLOAD_DIR/payload8.o" "$THIN_PKG/lib/member.o"
  PION_CACHE_DIR="$CAS_THIN" "$PIONC" test --no-run -o "$TMP/thin_bin_v2" "$THIN_PKG" > /dev/null
  if "$TMP/thin_bin_v2" 0 > /dev/null 2>&1; then
    echo "FAIL: warm CAS exported stale binary after thin archive member.o changed 7 -> 8" >&2
    exit 1
  fi

  LDS_PKG="$TMP/ldscript_obj_pkg"
  mkdir -p "$LDS_PKG/src" "$LDS_PKG/lib"
  wf > "$LDS_PKG/pion.toml" <<'EOF'
[package]
name = "ldscript_obj_pkg"
version = "0.1.0"

[link.test]
objects = ["lib/libpayload.so"]
EOF
  echo 'pub fn ok() -> Int { 1 }' > "$LDS_PKG/src/lib.pion"
  wf > "$LDS_PKG/lds_test.pion" <<'EOF'
extern "C" fn payload_val() -> Int
test "lds_is_7" { debug_assert(unsafe { payload_val() } == 7, "expected 7") }
EOF
  cp "$PAYLOAD_DIR/payload7.o" "$LDS_PKG/lib/member.o"
  printf 'INPUT(%s/lib/member.o)\n' "$LDS_PKG" > "$LDS_PKG/lib/libpayload.so"
  CAS_LDS="$TMP/cas_lds_obj"
  nr_seed_ccver "$CAS_LDS"
  PION_CACHE_DIR="$CAS_LDS" "$PIONC" test --no-run -o "$TMP/lds_bin_v1" "$LDS_PKG" > /dev/null
  "$TMP/lds_bin_v1" 0 > /dev/null
  cp "$LDS_PKG/lib/member.o" "$TMP/lds_member.orig"
  if PION_CACHE_DIR="$CAS_LDS" "$PIONC" test --no-run -o "$LDS_PKG/lib/member.o" "$LDS_PKG" > /dev/null 2>&1; then
    echo "FAIL: test --no-run -o overwrote member.o referenced by GNU ld script" >&2
    exit 1
  fi
  cmp -s "$TMP/lds_member.orig" "$LDS_PKG/lib/member.o"
  cp "$PAYLOAD_DIR/payload8.o" "$LDS_PKG/lib/member.o"
  PION_CACHE_DIR="$CAS_LDS" "$PIONC" test --no-run -o "$TMP/lds_bin_v2" "$LDS_PKG" > /dev/null
  if "$TMP/lds_bin_v2" 0 > /dev/null 2>&1; then
    echo "FAIL: warm CAS exported stale binary after ld script member.o changed 7 -> 8" >&2
    exit 1
  fi
fi
# R18-3: On Linux/macOS, `[link.test] search_paths=["lib"], libs=["payload"]` must NOT reject
# creating a NEW output with a non-existent foreign-platform name like `lib/payload.lib`.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  if [ ! -e "$LIB_PKG/lib/payload.lib" ]; then
    PION_CACHE_DIR="$CAS_LIB" "$PIONC" test --no-run --json -o "$LIB_PKG/lib/payload.lib" "$LIB_PKG" > "$TMP/lib_foreign_new.json"
    [ -x "$LIB_PKG/lib/payload.lib" ]
    rm -f "$LIB_PKG/lib/payload.lib"
  fi
fi
}

shared_cache() {
# `cache prune` and git `fetch` must preserve non-Pion files in `pins/` (`team.pin`,
# `team.pin.lock`, `team.pin.tmp.1`) AND preserve non-Pion bare repos in `repos-v2/`
# (`team.git/config` byte-identical), while still reaping stale Pion `<pid>_<ts>_<seq>.pin*`.
SH_PRUNE_ROOT="$TMP/shared_prune_root"
mkdir -p "$SH_PRUNE_ROOT/pins" "$SH_PRUNE_ROOT/repos-v2"
git init --bare -q "$SH_PRUNE_ROOT/repos-v2/team.git"
cp "$SH_PRUNE_ROOT/repos-v2/team.git/config" "$TMP/team_git_config.before"
printf 'keep-pin\n' > "$SH_PRUNE_ROOT/pins/team.pin"
printf 'keep-lock\n' > "$SH_PRUNE_ROOT/pins/team.pin.lock"
printf 'keep-tmp\n' > "$SH_PRUNE_ROOT/pins/team.pin.tmp.1"
printf '0123456789abcdef0123456789abcdef01234567\n' > "$SH_PRUNE_ROOT/pins/999_888_7.pin"
: > "$SH_PRUNE_ROOT/pins/999_888_7.pin.lock"
printf 'stale-tmp\n' > "$SH_PRUNE_ROOT/pins/999_888_7.pin.tmp.1"
PION_CACHE_DIR="$TMP/cas_sh_prune" PION_GIT_CACHE_DIR="$SH_PRUNE_ROOT" PION_GIT_PRUNE_GRACE_MS=0 \
  "$PIONC" cache prune --json > "$TMP/sh_prune.json"
[ -f "$SH_PRUNE_ROOT/pins/team.pin" ]
[ -f "$SH_PRUNE_ROOT/pins/team.pin.lock" ]
[ -f "$SH_PRUNE_ROOT/pins/team.pin.tmp.1" ]
[ ! -e "$SH_PRUNE_ROOT/pins/999_888_7.pin" ]
[ ! -e "$SH_PRUNE_ROOT/pins/999_888_7.pin.lock" ]
[ ! -e "$SH_PRUNE_ROOT/pins/999_888_7.pin.tmp.1" ]
cmp -s "$TMP/team_git_config.before" "$SH_PRUNE_ROOT/repos-v2/team.git/config"
# Also verify `fetch` of a real git dep into the same shared root preserves `team.pin*` and `team.git/config`.
PION_CACHE_DIR="$TMP/cas_sh_prune" PION_GIT_CACHE_DIR="$SH_PRUNE_ROOT" PION_GIT_PRUNE_GRACE_MS=0 \
  "$PIONC" fetch --json "$APP_GIT" > "$TMP/sh_fetch_git.json"
[ -f "$SH_PRUNE_ROOT/pins/team.pin" ]
[ -f "$SH_PRUNE_ROOT/pins/team.pin.lock" ]
[ -f "$SH_PRUNE_ROOT/pins/team.pin.tmp.1" ]
cmp -s "$TMP/team_git_config.before" "$SH_PRUNE_ROOT/repos-v2/team.git/config"

# Shared `PION_GIT_CACHE_DIR` containing ONLY non-Pion user files must report 0 git bytes in
# `cache stats --json` (consistent with `cache clear --all` leaving them untouched).
NOTES_GIT="$TMP/notes_only_git"
CAS_NOTES="$TMP/cas_notes"
mkdir -p "$NOTES_GIT" "$CAS_NOTES"
fill_bytes x 1024 "$NOTES_GIT/team-notes.txt"
PION_CACHE_DIR="$CAS_NOTES" PION_GIT_CACHE_DIR="$NOTES_GIT" "$PIONC" cache stats --json > "$TMP/stats_notes.json"
PION_CACHE_DIR="$CAS_NOTES" PION_GIT_CACHE_DIR="$NOTES_GIT" "$PIONC" cache clear --all --json > "$TMP/clear_notes.json"

# Local path registry mirror shares hardlinked 0444 git object inodes with the source repo:
# `cache clear --all` must NOT chmod(0666) those source repo objects on POSIX!
CAS_HL="$TMP/cas_hl"
REG_HL="$TMP/reg_hl"
PION_CACHE_DIR="$CAS_HL" PION_REGISTRY_CACHE_DIR="$REG_HL" "$PIONC" search --json --registry "$REG_REPO" gdep > "$TMP/search_hl.json"
python3 -S - "$REG_REPO" "$REG_HL" "$PIONC" "$CAS_HL" <<'PYEOF'
import os, stat, subprocess, sys
src_repo, reg_hl, pionc, cas_hl = sys.argv[1:5]
def obj_modes(root):
    res = {}
    obj_dir = os.path.join(root, ".git", "objects")
    for dp, _, fns in os.walk(obj_dir):
        for fn in fns:
            p = os.path.join(dp, fn)
            st = os.lstat(p)
            if stat.S_ISREG(st.st_mode):
                res[p] = (st.st_ino, stat.S_IMODE(st.st_mode))
    return res
before = obj_modes(src_repo)
assert len(before) > 0, "expected source repo git objects"
env = dict(os.environ, PION_CACHE_DIR=cas_hl, PION_REGISTRY_CACHE_DIR=reg_hl)
subprocess.run([pionc, "cache", "clear", "--all", "--json"], env=env, check=True, stdout=subprocess.DEVNULL)
after = obj_modes(src_repo)
assert after == before, f"source repo git object modes mutated!\nbefore={before}\nafter={after}"
assert not os.path.exists(reg_hl), f"expected reg_hl cleared, still exists: {os.listdir(reg_hl)}"
PYEOF

# Cache clear failure must propagate non-zero (both read-only 0555 dir AND unreadable 0100 dir!)
if [ "$(id -u)" != "0" ]; then
  RO_REG="$TMP/ro_reg"
  CAS_RO="$TMP/cas_ro"
  mkdir -p "$RO_REG/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.git" "$CAS_RO"
  printf 'x\n' > "$RO_REG/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.git/HEAD"
  chmod 555 "$RO_REG"
  if PION_CACHE_DIR="$CAS_RO" PION_REGISTRY_CACHE_DIR="$RO_REG" "$PIONC" cache clear --all --json > "$TMP/clear_ro.json" 2>&1; then
    chmod 755 "$RO_REG"
    echo "FAIL: cache clear --all on read-only registry dir unexpectedly succeeded" >&2
    exit 1
  fi
  chmod 755 "$RO_REG"
  grep -q '"ok":false' "$TMP/clear_ro.json"

  UNREAD_REG="$TMP/unread_reg"
  mkdir -p "$UNREAD_REG/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.git"
  printf 'x\n' > "$UNREAD_REG/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.git/HEAD"
  chmod 100 "$UNREAD_REG"
  if PION_CACHE_DIR="$CAS_RO" PION_REGISTRY_CACHE_DIR="$UNREAD_REG" "$PIONC" cache clear --all --json > "$TMP/clear_unread.json" 2>&1; then
    chmod 755 "$UNREAD_REG"
    echo "FAIL: cache clear --all on unreadable 0100 registry dir unexpectedly succeeded" >&2
    exit 1
  fi
  chmod 755 "$UNREAD_REG"
  grep -q '"ok":false' "$TMP/clear_unread.json"
  [ -f "$UNREAD_REG/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.git/HEAD" ]
fi

# Symlinked `pins` dir must emit an explicit stderr warning AND never publish into shared `testbin/`/`testmeta/`:
# - without `-o`: fail cleanly (cannot publish pinned CAS binary) with 0 shared testbin/testmeta files;
# - with `-o`: stage privately, export executable to `-o`, and leave 0 shared testbin/testmeta files;
# - partial multi-root failure with `-o`: must NOT print already-deleted `priv_obj` paths.
CAS_SYMPINS="$TMP/cas_sympins"
nr_seed_ccver "$CAS_SYMPINS"
REAL_PINS="$TMP/real_pins"
mkdir -p "$CAS_SYMPINS" "$REAL_PINS"
ln -s "$REAL_PINS" "$CAS_SYMPINS/pins"
if PION_CACHE_DIR="$CAS_SYMPINS" "$PIONC" test --no-run --json "$PKG1" > "$TMP/sympins_noout.json" 2> "$TMP/sympins_noout.err"; then
  echo "FAIL: unpinned --no-run without -o unexpectedly succeeded" >&2
  exit 1
fi
SYMPINS_OUT="$TMP/sympins_exported_bin"
PION_CACHE_DIR="$CAS_SYMPINS" "$PIONC" test --no-run -o "$SYMPINS_OUT" --json "$PKG1" > "$TMP/sympins_out.json" 2> "$TMP/sympins_out.err"
python3 -S - "$TMP" "$CAS_SYMPINS" "$NOTES_GIT/team-notes.txt" <<'PYEOF'
import json, os, subprocess, sys
tmp, cas, notes_file = sys.argv[1:4]
def load(name):
    return json.load(open(os.path.join(tmp, name)))

d = load("sh_prune.json")
assert d["ok"] is True and d["git_evicted"] == 0, d

d = load("stats_notes.json")
assert d["ok"] is True, d
assert d["git"]["files"] == 0 and d["git"]["bytes"] == 0 and d["total_bytes"] == 0, d

d = load("clear_notes.json")
assert d["ok"] is True and d["removed_bytes"] == 0, d
assert os.path.getsize(notes_file) == 1024

d = load("sympins_noout.json")
err = open(os.path.join(tmp, "sympins_noout.err")).read()
assert d["ok"] is False, d
assert "warning: CAS pins path" in err and "symlink" in err, f"missing symlink pins warning: {err!r}"
for b in ("testbin", "testmeta"):
    bd = os.path.join(cas, b)
    assert not os.path.exists(bd) or os.listdir(bd) == [], f"unexpected shared {b} files: {os.listdir(bd)}"

d = load("sympins_out.json")
err = open(os.path.join(tmp, "sympins_out.err")).read()
assert d["ok"] is True and d["no_run"] is True and len(d["binaries"]) == 1, d
assert "warning: CAS pins path" in err and "symlink" in err, f"missing symlink pins warning: {err!r}"
assert subprocess.run([d["binaries"][0]["binary"], "0"]).returncode == 0
for b in ("testbin", "testmeta"):
    bd = os.path.join(cas, b)
    assert not os.path.exists(bd) or os.listdir(bd) == [], f"unexpected shared {b} files: {os.listdir(bd)}"
PYEOF
if PION_CACHE_DIR="$CAS_SYMPINS" "$PIONC" test --no-run -o "$TMP/sympins_partial_out" "$P_GOOD" "$P_BAD" > "$TMP/sympins_partial.out" 2> "$TMP/sympins_partial.err"; then
  echo "FAIL: unpinned partial multi-root build unexpectedly succeeded" >&2
  exit 1
fi
if grep -qF "priv_obj" "$TMP/sympins_partial.out" || grep -qF "built good" "$TMP/sympins_partial.out"; then
  echo "FAIL: printed deleted priv_obj path in sympins_partial.out" >&2
  cat "$TMP/sympins_partial.out" >&2
  exit 1
fi
}

link_directives() {
# R14-1: `[link.test]` and `[link]` `c_sources` containing `#pragma comment(lib, ...)` (`.deplibs`
# on Linux clang+lld) must bypass binary-level CAS caching so updating the indirectly linked
# archive invalidates warm `test --no-run -o`, `build -o`, `test` and `bench` binaries (while
# cstub `.o` stays cached). A `.deplibs` entry that is a bare system library name (`m`) resolves
# like `[link] libs = ["m"]` and keeps the warm `nativebin:` hit; a bare name shadowed by a file
# in the working directory (lld tries the literal path first) must not.
if command -v clang >/dev/null 2>&1 && [ "$(uname -s)" = "Linux" ] && (command -v ld.lld >/dev/null 2>&1 || command -v lld >/dev/null 2>&1); then
  CSRC_DEPLIB_PKG="$TMP/csrc_deplib_pkg"
  mkdir -p "$CSRC_DEPLIB_PKG/src"
  CSRC_PAY_A="$CSRC_DEPLIB_PKG/payload.a"
  wf > "$CSRC_DEPLIB_PKG/pion.toml" <<'EOF'
[package]
name = "csrc_deplib_pkg"
version = "0.1.0"

[link]
c_sources = ["bridge.c"]
flags = ["-fuse-ld=lld"]
EOF
  wf > "$CSRC_DEPLIB_PKG/bridge.c" <<EOF
#include <stdint.h>
#pragma comment(lib, "$CSRC_PAY_A")
extern int64_t payload_val(void);
int64_t bridge_val(void) { return payload_val(); }
EOF
  wf > "$CSRC_DEPLIB_PKG/src/main.pion" <<'EOF'
extern "C" fn bridge_val() -> Int = "bridge_val"
pub fn main(world : World) -> Int {
  io_println(world, unsafe { bridge_val() }.to_string())
  0
}
EOF
  wf > "$CSRC_DEPLIB_PKG/src/lib_test.pion" <<'EOF'
test "csrc_deplib_payload" {
  debug_assert(unsafe { bridge_val() } == 7, "csrc_deplib_payload")
}
EOF
  wf > "$CSRC_DEPLIB_PKG/src/lib_bench.pion" <<'EOF'
bench "csrc_deplib_bench" {
  bench_loop {
    if (unsafe { bridge_val() }) != 7 {
      panic("csrc_deplib_bench")
    }
    black_box(unsafe { bridge_val() })
  }
}
EOF
  printf '#include <stdint.h>\nint64_t payload_val(void) { return 7; }\n' > "$CSRC_DEPLIB_PKG/p.c"
  clang -c "$CSRC_DEPLIB_PKG/p.c" -o "$CSRC_DEPLIB_PKG/p.o"
  ar rcs "$CSRC_PAY_A" "$CSRC_DEPLIB_PKG/p.o"
  CAS_CDEPLIB="$TMP/cas_csrc_deplib"
  mkdir -p "$CAS_CDEPLIB"
  nr_seed_ccver "$CAS_CDEPLIB"
  CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" test --no-run --json -o "$TMP/cdep_t1" "$CSRC_DEPLIB_PKG" > "$TMP/cdep_t1.json"
  "$TMP/cdep_t1" 0
  CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" build -o "$TMP/cdep_b1" "$CSRC_DEPLIB_PKG"
  [ "$("$TMP/cdep_b1")" = "7" ]
  CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" test "$CSRC_DEPLIB_PKG" > /dev/null
  CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" bench --iters 1 --samples 1 "$CSRC_DEPLIB_PKG" > /dev/null
  # Update ONLY payload.a (7 -> 8) without touching bridge.c or .pion
  printf '#include <stdint.h>\nint64_t payload_val(void) { return 8; }\n' > "$CSRC_DEPLIB_PKG/p.c"
  clang -c "$CSRC_DEPLIB_PKG/p.c" -o "$CSRC_DEPLIB_PKG/p.o"
  rm -f "$CSRC_PAY_A"
  ar rcs "$CSRC_PAY_A" "$CSRC_DEPLIB_PKG/p.o"
  CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" test --no-run --json -o "$TMP/cdep_t2" "$CSRC_DEPLIB_PKG" > "$TMP/cdep_t2.json"
  if "$TMP/cdep_t2" 0 > /dev/null 2>&1; then
    echo "FAIL: warm CAS test --no-run -o served stale binary after c_sources #pragma comment(lib) archive update" >&2
    exit 1
  fi
  CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" build -o "$TMP/cdep_b2" "$CSRC_DEPLIB_PKG"
  [ "$("$TMP/cdep_b2")" = "8" ] || {
    echo "FAIL: warm CAS build -o served stale binary after c_sources #pragma comment(lib) archive update" >&2
    exit 1
  }
  if CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" test "$CSRC_DEPLIB_PKG" > /dev/null 2>&1; then
    echo "FAIL: warm CAS test ran stale binary after c_sources #pragma comment(lib) archive update" >&2
    exit 1
  fi
  if CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" bench --iters 1 --samples 1 "$CSRC_DEPLIB_PKG" > /dev/null 2>&1; then
    echo "FAIL: warm CAS bench ran stale binary after c_sources #pragma comment(lib) archive update" >&2
    exit 1
  fi
  # Bare system library name: still a warm `nativebin:` hit (no hot-path regression).
  DEPLIB_SYS_PKG="$TMP/csrc_deplib_sys_pkg"
  mkdir -p "$DEPLIB_SYS_PKG/src"
  sed 's/csrc_deplib_pkg/csrc_deplib_sys_pkg/' "$CSRC_DEPLIB_PKG/pion.toml" > "$DEPLIB_SYS_PKG/pion.toml"
  printf '#include <stdint.h>\n#pragma comment(lib, "m")\nint64_t bridge_val(void) { return 7; }\n' > "$DEPLIB_SYS_PKG/bridge.c"
  cp "$CSRC_DEPLIB_PKG/src/main.pion" "$DEPLIB_SYS_PKG/src/main.pion"
  CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" build -o "$TMP/cdep_sys1" "$DEPLIB_SYS_PKG"
  CC=clang PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" build -o "$TMP/cdep_sys2" "$DEPLIB_SYS_PKG" > "$TMP/cdep_sys2.trace" 2>&1
  grep -q '\[cas\] bin=csrc_deplib_sys_pkg HIT' "$TMP/cdep_sys2.trace" || {
    echo "FAIL: #pragma comment(lib, \"m\") lost the warm nativebin: hit" >&2
    cat "$TMP/cdep_sys2.trace" >&2
    exit 1
  }
  [ "$("$TMP/cdep_sys2")" = "7" ]
  # Bare name shadowed by a file in the working directory: lld links `./zzdeplib` itself.
  DEPLIB_CWD_PKG="$TMP/csrc_deplib_cwd_pkg"
  mkdir -p "$DEPLIB_CWD_PKG/src"
  sed 's/csrc_deplib_pkg/csrc_deplib_cwd_pkg/' "$CSRC_DEPLIB_PKG/pion.toml" > "$DEPLIB_CWD_PKG/pion.toml"
  sed "s|$CSRC_PAY_A|zzdeplib|" "$CSRC_DEPLIB_PKG/bridge.c" > "$DEPLIB_CWD_PKG/bridge.c"
  cp "$CSRC_DEPLIB_PKG/src/main.pion" "$DEPLIB_CWD_PKG/src/main.pion"
  cp "$CSRC_PAY_A" "$DEPLIB_CWD_PKG/zzdeplib"
  (cd "$DEPLIB_CWD_PKG" && CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" build -o "$TMP/cdep_cwd1" .)
  [ "$("$TMP/cdep_cwd1")" = "8" ]
  printf '#include <stdint.h>\nint64_t payload_val(void) { return 9; }\n' > "$CSRC_DEPLIB_PKG/p.c"
  clang -c "$CSRC_DEPLIB_PKG/p.c" -o "$CSRC_DEPLIB_PKG/p.o"
  rm -f "$DEPLIB_CWD_PKG/zzdeplib"
  ar rcs "$DEPLIB_CWD_PKG/zzdeplib" "$CSRC_DEPLIB_PKG/p.o"
  (cd "$DEPLIB_CWD_PKG" && CC=clang PION_CACHE_DIR="$CAS_CDEPLIB" "$PIONC" build -o "$TMP/cdep_cwd2" .)
  [ "$("$TMP/cdep_cwd2")" = "9" ] || {
    echo "FAIL: warm CAS build -o served stale binary for cwd-shadowed #pragma comment(lib) name" >&2
    exit 1
  }
fi

# R14-1b: `pionc bench` follows the same binary-cache contract as `build`: a `[link] objects`
# input is not part of the `benchbin:` key, so updating it must rebuild instead of replaying.
BENCH_OBJ_PKG="$TMP/bench_obj_pkg"
mkdir -p "$BENCH_OBJ_PKG/src"
wf > "$BENCH_OBJ_PKG/pion.toml" <<'EOF'
[package]
name = "bench_obj_pkg"
version = "0.1.0"

[link]
objects = ["payload.o"]
EOF
wf > "$BENCH_OBJ_PKG/src/lib.pion" <<'EOF'
extern "C" fn payload_val() -> Int

bench "bench_obj_payload" {
  bench_loop {
    if (unsafe { payload_val() }) != 7 {
      panic("bench_obj_payload")
    }
    black_box(unsafe { payload_val() })
  }
}
EOF
cp "$PAYLOAD_DIR/payload7.o" "$BENCH_OBJ_PKG/payload.o"
CAS_BENCH_OBJ="$TMP/cas_bench_obj"
nr_seed_ccver "$CAS_BENCH_OBJ"
PION_CACHE_DIR="$CAS_BENCH_OBJ" "$PIONC" bench --iters 1 --samples 1 "$BENCH_OBJ_PKG" > /dev/null
cp "$PAYLOAD_DIR/payload8.o" "$BENCH_OBJ_PKG/payload.o"
if PION_CACHE_DIR="$CAS_BENCH_OBJ" "$PIONC" bench --iters 1 --samples 1 "$BENCH_OBJ_PKG" > /dev/null 2>&1; then
  echo "FAIL: warm CAS bench ran stale binary after [link] objects update" >&2
  exit 1
fi

# R14-2: Active `uctmp_*` binary must be pinned in CAS before link/run so concurrent
# `pionc cache prune` after the 60s grace window cannot delete an in-use test binary.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  python3 -S - "$TMP" "$PIONC" <<'PYEOF'
import json, os, select, subprocess, sys, time
from pathlib import Path

tmp = Path(sys.argv[1])
pionc = sys.argv[2]
root = tmp / "uctmp_live_pin"
app = root / "app"
(app / "src").mkdir(parents=True)
(app / "vendor").mkdir()
ready = root / "ready.fifo"
go = root / "go.fifo"
os.mkfifo(ready)
os.mkfifo(go)
(app / "pion.toml").write_text(
    '[package]\nname = "uctmp_live_pin"\nversion = "0.1.0"\n'
    '[link.test]\nc_sources = ["gate.c"]\nsearch_paths = ["vendor"]\n'
)
(app / "src/lib.pion").write_text("pub fn one() -> Int { 1 }\n")
(app / "src/lib_test.pion").write_text(
    'extern "C" fn wait_gate() -> Int\n'
    'test "first waits" { debug_assert(unsafe { wait_gate() } == 7, "gate") }\n'
    'test "second passes" { debug_assert(one() == 1, "one") }\n'
)
(app / "gate.c").write_text(
    "#include <fcntl.h>\n#include <unistd.h>\n#include <stdint.h>\n"
    f'int64_t wait_gate(void) {{ int fd = open("{ready}", O_WRONLY); '
    f'if (fd >= 0) {{ (void)write(fd, "r", 1); close(fd); }} '
    f'fd = open("{go}", O_RDONLY); char c = 0; '
    f'if (fd >= 0) {{ (void)read(fd, &c, 1); close(fd); }} return 7; }}\n'
)
cas = root / "cas"
cas.mkdir()
_seed = os.environ.get("PION_E2E_CCVER_SEED", "")
if _seed and os.path.isdir(_seed):
    import shutil
    _dst = cas / "ccver"
    _dst.mkdir(parents=True, exist_ok=True)
    for _fn in os.listdir(_seed):
        _sp, _dp = os.path.join(_seed, _fn), os.path.join(_dst, _fn)
        if os.path.isfile(_sp) and not os.path.exists(_dp):
            try: os.link(_sp, _dp)
            except OSError: shutil.copy2(_sp, _dp)
env = dict(os.environ, PION_CACHE_DIR=str(cas))
rd = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
wr = os.open(go, os.O_RDWR | os.O_NONBLOCK)
proc = subprocess.Popen(
    [pionc, "test", "--jobs", "1", "--isolate", "--json", str(app)],
    env=env,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    if not select.select([rd], [], [], 30)[0]:
        raise RuntimeError(f"test did not reach gate, rc={proc.poll()}")
    os.read(rd, 1)
    uctmps = list((cas / "testbin").glob("uctmp_*"))
    assert len(uctmps) == 1, f"expected 1 active uctmp_*, got {uctmps}"
    f = uctmps[0]
    old = time.time() - 120
    os.utime(f, (old, old))
    pr = subprocess.run([pionc, "cache", "prune", "--json"], env=env, capture_output=True, text=True, check=True)
    pd = json.loads(pr.stdout)
    assert pd["ok"] is True and pd["orphans_removed"] == 0, f"prune deleted pinned uctmp_*: {pd}"
    assert f.exists(), f"pinned uctmp_* disappeared after prune: {f}"
    os.write(wr, b"g")
    out, err = proc.communicate(timeout=30)
    assert proc.returncode == 0, f"expected rc=0, got {proc.returncode}: out={out} err={err}"
    td = json.loads(out)
    assert td["ok"] is True and td["passed"] == 2 and td["failed"] == 0, td
    left = list((cas / "testbin").glob("uctmp_*"))
    assert left == [], f"expected 0 leftover uctmp_* after exit, got {left}"
finally:
    os.close(rd)
    os.close(wr)
    if proc.poll() is None:
        proc.kill()
        proc.wait()
PYEOF
fi

# R14-3: Text-mode `pionc test --no-run` (no `-o`) failing link on uncacheable `[link.test]`
# must clean up its `.pion_uc.*` staging directory on every failure.
BAD_UC_PKG="$TMP/bad_uc_link_pkg"
CAS_BAD_UC="$TMP/cas_bad_uc_link"
mkdir -p "$BAD_UC_PKG/src" "$BAD_UC_PKG/empty_lib" "$CAS_BAD_UC"
nr_seed_ccver "$CAS_BAD_UC"
wf > "$BAD_UC_PKG/pion.toml" <<'EOF'
[package]
name = "bad_uc_link_pkg"
version = "0.1.0"

[link.test]
search_paths = ["empty_lib"]
libs = ["nonexistent_pion_r14_lib_xyz"]
EOF
wf > "$BAD_UC_PKG/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
wf > "$BAD_UC_PKG/src/lib_test.pion" <<'EOF'
test "t" { debug_assert(one() == 1, "one") }
EOF
for _r in 1 2 3; do
  if PION_CACHE_DIR="$CAS_BAD_UC" "$PIONC" test --no-run "$BAD_UC_PKG" > /dev/null 2>&1; then
    echo "FAIL: bad_uc_link_pkg unexpectedly succeeded" >&2
    exit 1
  fi
  LEFTOVER_UC="$(find "$CAS_BAD_UC/testbin" -maxdepth 1 -name '.pion_uc.*' 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$LEFTOVER_UC" != "0" ]; then
    echo "FAIL: text-mode failed --no-run leaked $LEFTOVER_UC .pion_uc.* dir(s) on run $_r" >&2
    exit 1
  fi
done

# R15-1: `[link.test]` `c_sources` embedding an external file via inline-asm `.incbin`
# must skip cstub/testmeta/testbin caching so updating the embedded blob invalidates warm runs.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  INCBIN_PKG="$TMP/incbin_pkg"
  CAS_INCBIN="$TMP/cas_incbin"
  mkdir -p "$INCBIN_PKG/src" "$CAS_INCBIN"
  nr_seed_ccver "$CAS_INCBIN"
  INCBIN_BLOB="$INCBIN_PKG/fixture.bin"
  wf > "$INCBIN_PKG/pion.toml" <<'EOF'
[package]
name = "incbin_pkg"
version = "0.1.0"

[link.test]
c_sources = ["asset.c"]
EOF
  wf > "$INCBIN_PKG/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
  wf > "$INCBIN_PKG/src/lib_test.pion" <<'EOF'
extern "C" fn asset_byte() -> Int = "asset_byte"
test "incbin_value" { debug_assert(unsafe { asset_byte() } == 7, "incbin changed") }
EOF
  if [ "$(uname -s)" = "Darwin" ]; then
    wf > "$INCBIN_PKG/asset.c" <<EOF
#include <stdint.h>
__asm__(".const_data\n_asset_data:\n.incbin \"$INCBIN_BLOB\"\n");
extern const unsigned char asset_data[];
int64_t asset_byte(void) { return (int64_t)asset_data[0]; }
EOF
  else
    wf > "$INCBIN_PKG/asset.c" <<EOF
#include <stdint.h>
__asm__(".pushsection .rodata\nasset_data:\n.incbin \"$INCBIN_BLOB\"\n.popsection\n");
extern const unsigned char asset_data[];
int64_t asset_byte(void) { return (int64_t)asset_data[0]; }
EOF
  fi
  printf '\007' > "$INCBIN_BLOB"
  PION_CACHE_DIR="$CAS_INCBIN" "$PIONC" test --no-run --json -o "$TMP/incbin_v1" "$INCBIN_PKG" > "$TMP/incbin_v1.json"
  "$TMP/incbin_v1" 0
  # R19-1: `-o` pointing to the `.incbin` embedded asset must be refused untouched.
  cp "$INCBIN_BLOB" "$TMP/incbin_blob.orig"
  if PION_CACHE_DIR="$CAS_INCBIN" "$PIONC" test --no-run --json -o "$INCBIN_BLOB" "$INCBIN_PKG" > "$TMP/incbin_overlap.json" 2>&1; then
    echo "FAIL: test --no-run -o unexpectedly overwrote .incbin asset file" >&2
    exit 1
  fi
  cmp -s "$TMP/incbin_blob.orig" "$INCBIN_BLOB"
  printf '\010' > "$INCBIN_BLOB"
  PION_CACHE_DIR="$CAS_INCBIN" "$PIONC" test --no-run --json -o "$TMP/incbin_v2" "$INCBIN_PKG" > "$TMP/incbin_v2.json"
  if "$TMP/incbin_v2" 0 > /dev/null 2>&1; then
    echo "FAIL: warm CAS served stale binary after .incbin blob changed (7 -> 8)" >&2
    exit 1
  fi
fi
}

testbin_restore() {
# R15-2: Restoring a normal cached `testbin/<hash>` without execute bits (0664) must NOT
# produce an unexecutable `ok:true` hit on `--no-run --json`; it must rebuild/repair executable perms.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  CAS_PERM_NORM="$TMP/cas_perm_norm"
  mkdir -p "$CAS_PERM_NORM"
  nr_seed_ccver "$CAS_PERM_NORM"
  PION_CACHE_DIR="$CAS_PERM_NORM" "$PIONC" test --no-run --json "$PKG1" > "$TMP/pn1.json"
  PN_BIN="$(json_first_binary "$TMP/pn1.json")"
  [ -f "$PN_BIN" ] || { echo "FAIL: missing binary in pn1.json: $(cat "$TMP/pn1.json")" >&2; exit 1; }
  chmod 0664 "$PN_BIN"
  PION_CACHE_DIR="$CAS_PERM_NORM" "$PIONC" test --no-run --json "$PKG1" > "$TMP/pn2.json"
  grep -q '"ok"[[:space:]]*:[[:space:]]*true' "$TMP/pn2.json" || { echo "FAIL: pn2.json not ok: $(cat "$TMP/pn2.json")" >&2; exit 1; }
  PN_BIN2="$(json_first_binary "$TMP/pn2.json")"
  [ -x "$PN_BIN2" ] || {
    echo "FAIL: cached testbin restored as 0664 remained non-executable after --no-run: $PN_BIN2" >&2
    exit 1
  }
  "$PN_BIN2" 0
fi

# R15-3: Linux `LD_RUN_PATH` must not leak stale `DT_RUNPATH` across warm CAS builds.
if [ "$(uname -s)" = "Linux" ] && command -v readelf >/dev/null 2>&1; then
  CAS_LDRP="$TMP/cas_ldrp"
  mkdir -p "$CAS_LDRP"
  nr_seed_ccver "$CAS_LDRP"
  LD_RUN_PATH="$TMP/rp_one" PION_CACHE_DIR="$CAS_LDRP" "$PIONC" test --no-run --json -o "$TMP/rp_bin1" "$PKG1" > "$TMP/rp1.json"
  readelf -d "$TMP/rp_bin1" | grep -q "rp_one"
  LD_RUN_PATH="$TMP/rp_two" PION_CACHE_DIR="$CAS_LDRP" "$PIONC" test --no-run --json -o "$TMP/rp_bin2" "$PKG1" > "$TMP/rp2.json"
  readelf -d "$TMP/rp_bin2" | grep -q "rp_two" || {
    echo "FAIL: warm CAS leaked stale LD_RUN_PATH (expected rp_two)" >&2
    readelf -d "$TMP/rp_bin2" >&2 || true
    exit 1
  }
  if readelf -d "$TMP/rp_bin2" | grep -q "rp_one"; then
    echo "FAIL: warm CAS binary still contained stale rp_one in DT_RUNPATH" >&2
    exit 1
  fi
fi
}

link_invalidation() {
# R16-1: `[link.test] cc_flags = ["@/abs/flags.rsp"]` must bypass cstub/testbin caching so
# modifying the response file (-DASSET_VALUE=7 -> 8) invalidates warm CAS builds.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  RSP_PKG="$TMP/cc_rsp_pkg"
  CAS_RSP="$TMP/cas_cc_rsp"
  mkdir -p "$RSP_PKG/src" "$CAS_RSP"
  nr_seed_ccver "$CAS_RSP"
  RSP_FILE="$TMP/compiler-flags.rsp"
  wf > "$RSP_PKG/pion.toml" <<EOF
[package]
name = "cc_rsp_pkg"
version = "0.1.0"

[link.test]
c_sources = ["bridge.c"]
cc_flags = ["@$RSP_FILE"]
EOF
  wf > "$RSP_PKG/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
  wf > "$RSP_PKG/src/lib_test.pion" <<'EOF'
extern "C" fn bridge() -> Int = "bridge"
test "rsp_value" { debug_assert(unsafe { bridge() } == 7, "rsp changed") }
EOF
  printf '#include <stdint.h>\nint64_t bridge(void) { return ASSET_VALUE; }\n' > "$RSP_PKG/bridge.c"
  printf '%s\n' "-DASSET_VALUE=7" > "$RSP_FILE"
  PION_CACHE_DIR="$CAS_RSP" "$PIONC" test --no-run --json -o "$TMP/rsp_v1" "$RSP_PKG" > "$TMP/rsp_v1.json"
  "$TMP/rsp_v1" 0
  # R18-1a: `-o` pointing to `@flags.rsp` must be refused without overwriting the response file.
  cp "$RSP_FILE" "$TMP/rsp_file.orig"
  if PION_CACHE_DIR="$CAS_RSP" "$PIONC" test --no-run --json -o "$RSP_FILE" "$RSP_PKG" > "$TMP/rsp_overlap.json" 2>&1; then
    echo "FAIL: test --no-run -o unexpectedly overwrote @flags.rsp" >&2
    exit 1
  fi
  cmp -s "$TMP/rsp_file.orig" "$RSP_FILE"
  printf '%s\n' "-DASSET_VALUE=8" > "$RSP_FILE"
  PION_CACHE_DIR="$CAS_RSP" "$PIONC" test --no-run --json -o "$TMP/rsp_v2" "$RSP_PKG" > "$TMP/rsp_v2.json"
  if "$TMP/rsp_v2" 0 > /dev/null 2>&1; then
    echo "FAIL: warm CAS served stale binary after cc_flags @rsp file changed (7 -> 8)" >&2
    exit 1
  fi
fi

# R16-2: Comments mentioning `#embed` or `.incbin` in C sources must NOT trigger
# false-positive uncacheable-cstub / `-o` overwrite refusal.
CMT_PKG="$TMP/cmt_embed_pkg"
CAS_CMT="$TMP/cas_cmt_embed"
mkdir -p "$CMT_PKG/src" "$CAS_CMT"
nr_seed_ccver "$CAS_CMT"
wf > "$CMT_PKG/pion.toml" <<'EOF'
[package]
name = "cmt_embed_pkg"
version = "0.1.0"

[link.test]
c_sources = ["bridge.c"]
EOF
wf > "$CMT_PKG/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
wf > "$CMT_PKG/src/lib_test.pion" <<'EOF'
extern "C" fn bridge() -> Int = "bridge"
test "cmt_ok" { debug_assert(unsafe { bridge() } == 7, "ok") }
EOF
printf '#include <stdint.h>\nint64_t bridge(void) { return 7; }\n' > "$CMT_PKG/bridge.c"
PION_CACHE_DIR="$CAS_CMT" "$PIONC" test --no-run --json -o "$TMP/cmt_out_v1" "$CMT_PKG" > "$TMP/cmt1.json"
"$TMP/cmt_out_v1" 0
printf '/* Design note: #embed and .incbin are unnecessary here. */\n// #embed\n#include <stdint.h>\nint64_t bridge(void) { return 7; }\n' > "$CMT_PKG/bridge.c"
PION_CACHE_DIR="$CAS_CMT" "$PIONC" test --no-run --json -o "$TMP/cmt_out_v2" "$CMT_PKG" > "$TMP/cmt2.json"
"$TMP/cmt_out_v2" 0
# R17-3: Ordinary struct field access `o.include_tests` compiles cleanly under `--no-run`.
printf '#include <stdint.h>\nstruct options { int include_tests; };\nint64_t bridge(void) { struct options o = {7}; return o.include_tests; }\n' > "$CMT_PKG/bridge.c"
PION_CACHE_DIR="$CAS_CMT" "$PIONC" test --no-run --json -o "$TMP/cmt_out_v3" "$CMT_PKG" > "$TMP/cmt3.json"
"$TMP/cmt_out_v3" 0
# Native C builds always use atomic create-exclusive (never overwrite an existing file).
printf 'existing-data\n' > "$TMP/cmt_existing_data"
if PION_CACHE_DIR="$CAS_CMT" "$PIONC" test --no-run --json -o "$TMP/cmt_existing_data" "$CMT_PKG" > "$TMP/cmt_exist_err.json" 2>&1; then
  echo "FAIL: native c_sources test --no-run -o unexpectedly overwrote existing file" >&2
  exit 1
fi
[ "$(cat "$TMP/cmt_existing_data")" = "existing-data" ]

# R17-1: `__has_include("generated-config.h")` transitioning from absent (7) to created (8)
# must never serve a stale binary under `pionc test --no-run`.
HASINC_PKG="$TMP/hasinc_pkg"
CAS_HASINC="$TMP/cas_hasinc"
mkdir -p "$HASINC_PKG/src" "$CAS_HASINC"
nr_seed_ccver "$CAS_HASINC"
wf > "$HASINC_PKG/pion.toml" <<'EOF'
[package]
name = "hasinc_pkg"
version = "0.1.0"

[link.test]
c_sources = ["bridge.c"]
EOF
wf > "$HASINC_PKG/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
wf > "$HASINC_PKG/src/lib_test.pion" <<'EOF'
extern "C" fn bridge() -> Int = "bridge"
test "hasinc_val" { debug_assert(unsafe { bridge() } == 7, "expected 7") }
EOF
wf > "$HASINC_PKG/bridge.c" <<'EOF'
#include <stdint.h>
#if __has_include("generated-config.h")
#include "generated-config.h"
#else
#define VALUE 7
#endif
int64_t bridge(void) { return VALUE; }
EOF
PION_CACHE_DIR="$CAS_HASINC" "$PIONC" test --no-run --json -o "$TMP/hasinc_out_v1" "$HASINC_PKG" > "$TMP/hasinc1.json"
"$TMP/hasinc_out_v1" 0
printf '#define VALUE 8\n' > "$HASINC_PKG/generated-config.h"
PION_CACHE_DIR="$CAS_HASINC" "$PIONC" test --no-run --json -o "$TMP/hasinc_out_v2" "$HASINC_PKG" > "$TMP/hasinc2.json"
if "$TMP/hasinc_out_v2" 0 > /dev/null 2>&1; then
  echo "FAIL: warm CAS served stale binary after __has_include target generated-config.h was created" >&2
  exit 1
fi

# R17-2 + R18-1b + R18-4: GCC auto-loaded `config.h.gch` (with `#include "config.h"` first so
# GCC genuinely loads the PCH, verified via `gcc -H` showing `! ...config.h.gch`) must never
# serve a stale binary when rebuilt 7 -> 8 and must refuse `-o config.h.gch` untouched.
if [ "$(uname -s)" = "Linux" ] && command -v gcc >/dev/null 2>&1; then
  GCH_PKG="$TMP/gch_pkg"
  CAS_GCH="$TMP/cas_gch"
  mkdir -p "$GCH_PKG/src" "$CAS_GCH"
  nr_seed_ccver "$CAS_GCH"
  wf > "$GCH_PKG/pion.toml" <<'EOF'
[package]
name = "gch_pkg"
version = "0.1.0"

[link.test]
c_sources = ["bridge.c"]
EOF
  wf > "$GCH_PKG/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
  wf > "$GCH_PKG/src/lib_test.pion" <<'EOF'
extern "C" fn bridge() -> Int = "bridge"
test "gch_val" { debug_assert(unsafe { bridge() } == 7, "expected 7") }
EOF
  printf '#include "config-value.h"\n' > "$GCH_PKG/config.h"
  printf '#include "config.h"\nlong bridge(void) { return VALUE; }\n' > "$GCH_PKG/bridge.c"
  printf '#define VALUE 7\n' > "$GCH_PKG/config-value.h"
  gcc -x c-header "$GCH_PKG/config.h" -o "$GCH_PKG/config.h.gch"
  gcc -H -c "$GCH_PKG/bridge.c" -o "$TMP/gch_probe.o" 2> "$TMP/gch_probe.H"
  grep -qF "! $GCH_PKG/config.h.gch" "$TMP/gch_probe.H"
  CC=gcc PION_CACHE_DIR="$CAS_GCH" "$PIONC" test --no-run --json -o "$TMP/gch_out_v1" "$GCH_PKG" > "$TMP/gch1.json"
  "$TMP/gch_out_v1" 0
  cp "$GCH_PKG/config.h.gch" "$TMP/config.h.gch.orig"
  if CC=gcc PION_CACHE_DIR="$CAS_GCH" "$PIONC" test --no-run --json -o "$GCH_PKG/config.h.gch" "$GCH_PKG" > "$TMP/gch_overlap.json" 2>&1; then
    echo "FAIL: test --no-run -o unexpectedly overwrote GCC precompiled header config.h.gch" >&2
    exit 1
  fi
  cmp -s "$TMP/config.h.gch.orig" "$GCH_PKG/config.h.gch"
  printf '#define VALUE 8\n' > "$GCH_PKG/config-value.h"
  gcc -x c-header "$GCH_PKG/config.h" -o "$GCH_PKG/config.h.gch"
  CC=gcc PION_CACHE_DIR="$CAS_GCH" "$PIONC" test --no-run --json -o "$TMP/gch_out_v2" "$GCH_PKG" > "$TMP/gch2.json"
  if "$TMP/gch_out_v2" 0 > /dev/null 2>&1; then
    echo "FAIL: warm CAS served stale binary after GCC auto-loaded config.h.gch changed (7 -> 8)" >&2
    exit 1
  fi
fi

# R18-2: Bare-file `pionc test --no-run -lfixture` with `LIBRARY_PATH` must refuse overwriting
# the linked `libfixture.a` archive while still exporting cleanly to a new path.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  BARE_LIB_DIR="$TMP/bare_lib_dir"
  CAS_BARE_LIB="$TMP/cas_bare_lib"
  mkdir -p "$BARE_LIB_DIR" "$CAS_BARE_LIB"
  nr_seed_ccver "$CAS_BARE_LIB"
  printf 'extern "C" fn payload_val() -> Int\ntest "bare_lib" { debug_assert(unsafe { payload_val() } == 7, "v7") }\n' > "$BARE_LIB_DIR/suite_test.pion"
  cp "$PAYLOAD_DIR/payload7.o" "$BARE_LIB_DIR/member.o"
  ar rcs "$BARE_LIB_DIR/libfixture.a" "$BARE_LIB_DIR/member.o"
  LIBRARY_PATH="$BARE_LIB_DIR" PION_CACHE_DIR="$CAS_BARE_LIB" "$PIONC" test --no-run --json -lfixture -o "$TMP/bare_lib_out" "$BARE_LIB_DIR/suite_test.pion" > "$TMP/bare_lib_ok.json"
  "$TMP/bare_lib_out" 0
  cp "$BARE_LIB_DIR/libfixture.a" "$TMP/bare_libfixture.a.orig"
  if LIBRARY_PATH="$BARE_LIB_DIR" PION_CACHE_DIR="$CAS_BARE_LIB" "$PIONC" test --no-run --json -lfixture -o "$BARE_LIB_DIR/libfixture.a" "$BARE_LIB_DIR/suite_test.pion" > "$TMP/bare_lib_err.json" 2>&1; then
    echo "FAIL: bare-file test --no-run -lfixture -o overwrote linked libfixture.a" >&2
    exit 1
  fi
  cmp -s "$TMP/bare_libfixture.a.orig" "$BARE_LIB_DIR/libfixture.a"
fi

# R16-3: Macro-constructed `.incbin` (`#define GAS_OP(x) "." #x`) must also be caught via
# `cc -E` adjacent-string folding so updating the embedded blob invalidates warm CAS builds.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  MINCBIN_PKG="$TMP/macro_incbin_pkg"
  CAS_MINCBIN="$TMP/cas_macro_incbin"
  mkdir -p "$MINCBIN_PKG/src" "$CAS_MINCBIN"
  nr_seed_ccver "$CAS_MINCBIN"
  MINCBIN_BLOB="$MINCBIN_PKG/data.bin"
  wf > "$MINCBIN_PKG/pion.toml" <<'EOF'
[package]
name = "macro_incbin_pkg"
version = "0.1.0"

[link.test]
c_sources = ["bridge.c"]
EOF
  wf > "$MINCBIN_PKG/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
  wf > "$MINCBIN_PKG/src/lib_test.pion" <<'EOF'
extern "C" fn bridge() -> Int = "bridge"
test "macro_incbin_value" { debug_assert(unsafe { bridge() } == 7, "macro incbin changed") }
EOF
  if [ "$(uname -s)" = "Darwin" ]; then
    wf > "$MINCBIN_PKG/bridge.c" <<EOF
#include <stdint.h>
#define GAS_OP(name) "." #name
__asm__(".const_data\n_asset_data:\n" GAS_OP(incbin) " \"$MINCBIN_BLOB\"\n");
extern const unsigned char asset_data[];
int64_t bridge(void) { return (int64_t)asset_data[0]; }
EOF
  else
    wf > "$MINCBIN_PKG/bridge.c" <<EOF
#include <stdint.h>
#define GAS_OP(name) "." #name
__asm__(".pushsection .rodata\nasset_data:\n" GAS_OP(incbin) " \"$MINCBIN_BLOB\"\n.popsection\n");
extern const unsigned char asset_data[];
int64_t bridge(void) { return (int64_t)asset_data[0]; }
EOF
  fi
  printf '\007' > "$MINCBIN_BLOB"
  PION_CACHE_DIR="$CAS_MINCBIN" "$PIONC" test --no-run --json -o "$TMP/mincbin_v1" "$MINCBIN_PKG" > "$TMP/mincbin_v1.json"
  "$TMP/mincbin_v1" 0
  printf '\010' > "$MINCBIN_BLOB"
  PION_CACHE_DIR="$CAS_MINCBIN" "$PIONC" test --no-run --json -o "$TMP/mincbin_v2" "$MINCBIN_PKG" > "$TMP/mincbin_v2.json"
  if "$TMP/mincbin_v2" 0 > /dev/null 2>&1; then
    echo "FAIL: warm CAS served stale binary after macro-built GAS_OP(incbin) blob changed (7 -> 8)" >&2
    exit 1
  fi
fi

# R19-2 + R19-3: Pure-Pion `-o` must allow repeated export even when an unrelated sibling
# `<out>.gch` exists, while refusing to overwrite selected `PION_RT_LIB` or `PION_WASM_RT`.
R19_PURE="$TMP/r19_pure_pkg"
CAS_R19="$TMP/cas_r19_pure"
mkdir -p "$R19_PURE/src" "$CAS_R19"
nr_seed_ccver "$CAS_R19"
wf > "$R19_PURE/pion.toml" <<'EOF'
[package]
name = "r19_pure"
version = "0.1.0"
EOF
printf 'pub fn one() -> Int { 1 }\n' > "$R19_PURE/src/lib.pion"
printf 'test "one" { debug_assert(one() == 1, "one") }\n' > "$R19_PURE/src/lib_test.pion"
R19_OUT="$TMP/r19_pure_tool"
PION_CACHE_DIR="$CAS_R19" "$PIONC" test --no-run --json -o "$R19_OUT" "$R19_PURE" > "$TMP/r19_p1.json"
"$R19_OUT" 0
printf 'unrelated sibling\n' > "${R19_OUT}.gch"
PION_CACHE_DIR="$CAS_R19" "$PIONC" test --no-run --json -o "$R19_OUT" "$R19_PURE" > "$TMP/r19_p2.json"
"$R19_OUT" 0
rm -f "${R19_OUT}.gch"
if [ -n "${PION_RT_LIB:-}" ] && [ -f "$PION_RT_LIB" ]; then
  R19_RT_COPY="$TMP/r19_libpionrt.a"
  cp "$PION_RT_LIB" "$R19_RT_COPY"
  if PION_RT_LIB="$R19_RT_COPY" PION_CACHE_DIR="$CAS_R19" "$PIONC" test --no-run --json -o "$R19_RT_COPY" "$R19_PURE" > "$TMP/r19_rt_err.json" 2>&1; then
    echo "FAIL: test --no-run -o unexpectedly overwrote PION_RT_LIB" >&2
    exit 1
  fi
  cmp -s "$PION_RT_LIB" "$R19_RT_COPY"
fi
R19_WASM_RT="$TMP/r19_pion_wasm_rt.mjs"
printf '// dummy wasm runner\n' > "$R19_WASM_RT"
cp "$R19_WASM_RT" "$TMP/r19_wasm_rt.orig"
if PION_WASM_RT="$R19_WASM_RT" PION_CACHE_DIR="$CAS_R19" "$PIONC" test --target wasm32 --no-run --json -o "$R19_WASM_RT" "$R19_PURE" > "$TMP/r19_wrt_err.json" 2>&1; then
  echo "FAIL: test --target wasm32 --no-run -o unexpectedly overwrote PION_WASM_RT" >&2
  exit 1
fi
cmp -s "$TMP/r19_wasm_rt.orig" "$R19_WASM_RT"

# R20-1: `-o` targeting active `CC` driver script on a pure-Pion package must be refused untouched.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  R20_CC="$TMP/r20_fake_cc.sh"
  REAL_CC="$(command -v cc)"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$REAL_CC" > "$R20_CC"
  chmod +x "$R20_CC"
  cp "$R20_CC" "$TMP/r20_fake_cc.orig"
  if CC="$R20_CC" PION_CACHE_DIR="$CAS_R19" "$PIONC" test --no-run --json -o "$R20_CC" "$R19_PURE" > "$TMP/r20_cc_err.json" 2>&1; then
    echo "FAIL: test --no-run -o unexpectedly overwrote active CC driver script" >&2
    exit 1
  fi
  cmp -s "$TMP/r20_fake_cc.orig" "$R20_CC"
fi

# R20-2: `-l m` (even with empty LIBRARY_PATH/LD_RUN_PATH) must enforce atomic no-replace on `-o`.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  R20_EXIST="$TMP/r20_lm_existing"
  printf 'caller-data\n' > "$R20_EXIST"
  if LIBRARY_PATH="" LD_RUN_PATH="" PION_CACHE_DIR="$CAS_R19" "$PIONC" test --no-run --json -l m -o "$R20_EXIST" "$R19_PURE" > "$TMP/r20_lm_err.json" 2>&1; then
    echo "FAIL: test --no-run -l m -o unexpectedly overwrote existing file" >&2
    exit 1
  fi
  [ "$(cat "$R20_EXIST")" = "caller-data" ]
fi

# R21-1: Under the unified `nativebin:` contract (`SPEC.md` §6), `--no-run` matches
# `pionc build`/`pionc test`: a `CC` wrapper secretly injecting `-L` is outside the
# contract, while explicit `[link] search_paths` MUST `BYPASS` (`reason=search_paths`)
# and validated static `[link] objects` MUST cache by content SHA-256 (`MISS -> HIT`,
# then `MISS` when the archive changes 7 -> 8).
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  R21_LIB_DIR="$TMP/r21_lib"
  R21_SP_PKG="$R21_LIB_DIR/sp_pkg"
  R21_OBJ_PKG="$R21_LIB_DIR/obj_pkg"
  CAS_R21_LIB="$TMP/cas_r21_lib"
  mkdir -p "$R21_SP_PKG/src" "$R21_SP_PKG/lib" "$R21_OBJ_PKG/src" "$R21_OBJ_PKG/lib" "$CAS_R21_LIB"
  nr_seed_ccver "$CAS_R21_LIB"
  REAL_CC="$(command -v cc)"

  wf > "$R21_SP_PKG/pion.toml" <<'EOF'
[package]
name = "r21_spcheck"
version = "0.1.0"

[link]
search_paths = ["lib"]
libs = ["r21payload"]
EOF
  printf 'pub fn one() -> Int { 1 }\n' > "$R21_SP_PKG/src/lib.pion"
  wf > "$R21_SP_PKG/src/lib_test.pion" <<'EOF'
extern "C" fn r21_sample_val() -> Int
test "seven" { debug_assert(unsafe { r21_sample_val() } == 7, "val") }
EOF
  printf 'long r21_sample_val(void) { return 7; }\n' | "$REAL_CC" -c -x c -o "$R21_SP_PKG/lib/s.o" -
  ar rcs "$R21_SP_PKG/lib/libr21payload.a" "$R21_SP_PKG/lib/s.o"
  LIBRARY_PATH="" LD_RUN_PATH="" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_R21_LIB" \
    "$PIONC" test --no-run --json -o "$R21_LIB_DIR/sp_v1" "$R21_SP_PKG" > "$TMP/r21_sp_v1.json" 2> "$TMP/r21_sp_v1.trace"
  grep -q '^\[cas\] test=r21_spcheck BYPASS bin=.* reason=search_paths$' "$TMP/r21_sp_v1.trace" || { echo "FAIL: R21-1 search_paths did not BYPASS: $(cat "$TMP/r21_sp_v1.trace")" >&2; exit 1; }
  "$R21_LIB_DIR/sp_v1" 0
  printf 'long r21_sample_val(void) { return 8; }\n' | "$REAL_CC" -c -x c -o "$R21_SP_PKG/lib/s.o" -
  ar rcs "$R21_SP_PKG/lib/libr21payload.a" "$R21_SP_PKG/lib/s.o"
  LIBRARY_PATH="" LD_RUN_PATH="" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_R21_LIB" \
    "$PIONC" test --no-run --json -o "$R21_LIB_DIR/sp_v2" "$R21_SP_PKG" > "$TMP/r21_sp_v2.json" 2> "$TMP/r21_sp_v2.trace"
  grep -q '^\[cas\] test=r21_spcheck BYPASS bin=.* obj=HIT reason=search_paths$' "$TMP/r21_sp_v2.trace" || { echo "FAIL: R21-1 search_paths v2 did not reuse obj + BYPASS: $(cat "$TMP/r21_sp_v2.trace")" >&2; exit 1; }
  if "$R21_LIB_DIR/sp_v2" 0 > /dev/null 2>&1; then
    echo "FAIL: test --no-run served stale cached binary after search_paths archive changed (7 -> 8)" >&2
    exit 1
  fi

  wf > "$R21_OBJ_PKG/pion.toml" <<'EOF'
[package]
name = "r21_objcheck"
version = "0.1.0"

[link]
objects = ["lib/libr21payload.a"]
EOF
  printf 'pub fn one() -> Int { 1 }\n' > "$R21_OBJ_PKG/src/lib.pion"
  wf > "$R21_OBJ_PKG/src/lib_test.pion" <<'EOF'
extern "C" fn r21_sample_val() -> Int
test "seven" { debug_assert(unsafe { r21_sample_val() } == 7, "val") }
EOF
  printf 'long r21_sample_val(void) { return 7; }\n' | "$REAL_CC" -c -x c -o "$R21_OBJ_PKG/lib/s.o" -
  ar rcs "$R21_OBJ_PKG/lib/libr21payload.a" "$R21_OBJ_PKG/lib/s.o"
  LIBRARY_PATH="" LD_RUN_PATH="" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_R21_LIB" \
    "$PIONC" test --no-run --json -o "$R21_LIB_DIR/obj_v1" "$R21_OBJ_PKG" > "$TMP/r21_obj_v1.json" 2> "$TMP/r21_obj_v1.trace"
  grep -q '^\[cas\] test=r21_objcheck MISS bin=' "$TMP/r21_obj_v1.trace" || { echo "FAIL: R21-1 objects v1 expected MISS: $(cat "$TMP/r21_obj_v1.trace")" >&2; exit 1; }
  "$R21_LIB_DIR/obj_v1" 0
  LIBRARY_PATH="" LD_RUN_PATH="" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_R21_LIB" \
    "$PIONC" test --no-run --json -o "$R21_LIB_DIR/obj_v1b" "$R21_OBJ_PKG" > "$TMP/r21_obj_v1b.json" 2> "$TMP/r21_obj_v1b.trace"
  grep -q '^\[cas\] test=r21_objcheck HIT bin=' "$TMP/r21_obj_v1b.trace" || { echo "FAIL: R21-1 objects v1b expected HIT: $(cat "$TMP/r21_obj_v1b.trace")" >&2; exit 1; }
  "$R21_LIB_DIR/obj_v1b" 0
  printf 'long r21_sample_val(void) { return 8; }\n' | "$REAL_CC" -c -x c -o "$R21_OBJ_PKG/lib/s.o" -
  ar rcs "$R21_OBJ_PKG/lib/libr21payload.a" "$R21_OBJ_PKG/lib/s.o"
  LIBRARY_PATH="" LD_RUN_PATH="" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_R21_LIB" \
    "$PIONC" test --no-run --json -o "$R21_LIB_DIR/obj_v2" "$R21_OBJ_PKG" > "$TMP/r21_obj_v2.json" 2> "$TMP/r21_obj_v2.trace"
  grep -q '^\[cas\] test=r21_objcheck MISS bin=.* obj=HIT$' "$TMP/r21_obj_v2.trace" || { echo "FAIL: R21-1 objects v2 expected MISS obj=HIT: $(cat "$TMP/r21_obj_v2.trace")" >&2; exit 1; }
  if "$R21_LIB_DIR/obj_v2" 0 > /dev/null 2>&1; then
    echo "FAIL: test --no-run served stale cached binary after objects archive changed (7 -> 8)" >&2
    exit 1
  fi
fi

# R21-2: PATH lookup for active CC must match OS execvp semantics (skip non-executable files/dirs):
# `-o` targeting an earlier non-executable PATH entry must succeed, while `-o` targeting the later
# executable driver script must be refused untouched.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  R21_EARLY="$TMP/r21_path_early"
  R21_LATE="$TMP/r21_path_late"
  mkdir -p "$R21_EARLY" "$R21_LATE"
  R21_UNUSED="$R21_EARLY/r21-review-cc"
  printf 'non-exec data\n' > "$R21_UNUSED"
  chmod 0644 "$R21_UNUSED"
  REAL_CC="$(command -v cc)"
  R21_EXEC_CC="$R21_LATE/r21-review-cc"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$REAL_CC" > "$R21_EXEC_CC"
  chmod 0755 "$R21_EXEC_CC"
  cp "$R21_EXEC_CC" "$TMP/r21_exec_cc.orig"
  if PATH="$R21_EARLY:$R21_LATE:$PATH" CC="r21-review-cc" PION_CACHE_DIR="$CAS_R19" \
    "$PIONC" test --no-run --json -o "$R21_EXEC_CC" "$R19_PURE" > "$TMP/r21_exec_err.json" 2>&1; then
    echo "FAIL: test --no-run -o unexpectedly overwrote selected executable CC in later PATH entry" >&2
    exit 1
  fi
  cmp -s "$TMP/r21_exec_cc.orig" "$R21_EXEC_CC"
  PATH="$R21_EARLY:$R21_LATE:$PATH" CC="r21-review-cc" PION_CACHE_DIR="$CAS_R19" \
    "$PIONC" test --no-run --json -o "$R21_UNUSED" "$R19_PURE" > "$TMP/r21_unused_ok.json"
  "$R21_UNUSED" 0
fi

# R22-1: POSIX PATH containing a literal semicolon in a directory name (`tool;chain`) must still
# split strictly on `:` so the selected CC driver stays protected against `-o` overwrite.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  R22_SEMI_DIR="$TMP/r22_tool;chain"
  mkdir -p "$R22_SEMI_DIR"
  REAL_CC="$(command -v cc)"
  R22_SEMI_CC="$R22_SEMI_DIR/r22-review-cc"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$REAL_CC" > "$R22_SEMI_CC"
  chmod 0755 "$R22_SEMI_CC"
  cp "$R22_SEMI_CC" "$TMP/r22_semi_cc.orig"
  if PATH="$R22_SEMI_DIR:$PATH" CC="r22-review-cc" PION_CACHE_DIR="$CAS_R19" \
    "$PIONC" test --no-run --json -o "$R22_SEMI_CC" "$R19_PURE" > "$TMP/r22_semi_err.json" 2>&1; then
    echo "FAIL: test --no-run -o unexpectedly overwrote CC in POSIX PATH dir containing semicolon" >&2
    exit 1
  fi
  cmp -s "$TMP/r22_semi_cc.orig" "$R22_SEMI_CC"
fi

# R22-2: Relative bare `-o r22-suite` and `-o ./r22-suite` must report a directly-executable
# `"binary"` in `--json` so `<binary> <idx>` works without ENOENT.
R22_REL_DIR="$TMP/r22_rel_cwd"
mkdir -p "$R22_REL_DIR"
(
  cd "$R22_REL_DIR"
  PION_CACHE_DIR="$CAS_R19" "$PIONC" test --no-run --json -o r22-suite "$R19_PURE" > "$TMP/r22_rel1.json"
  PION_CACHE_DIR="$CAS_R19" "$PIONC" test --no-run --json -o ./r22-suite-dot "$R19_PURE" > "$TMP/r22_rel2.json"
)

# R23-1 + R23-2: Relative PION_CACHE_DIR (no -o), relative PION_WASM_RT, and POSIX literal
# filename `'C:\suite'` must all emit host-absolute manifest paths that execute from another cwd.
R23_ROOT="$TMP/r23_root"
R23_WORKER="$TMP/r23_worker"
mkdir -p "$R23_ROOT" "$R23_WORKER"
cp "$R19_WASM_RT" "$R23_ROOT/runner.mjs"
(
  cd "$R23_ROOT"
  PION_CACHE_DIR="rel_native_cas" "$PIONC" test --no-run --json "$R19_PURE" > "$TMP/r23_rel_nat.json"
  PION_CACHE_DIR="rel_wasm_cas" PION_WASM_RT="runner.mjs" "$PIONC" test --target wasm32 --no-run --json "$R19_PURE" > "$TMP/r23_rel_wasm.json"
)
R23_CHECK_DRV=0
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  R23_CHECK_DRV=1
  (
    cd "$R23_ROOT"
    PION_CACHE_DIR="$CAS_R19" "$PIONC" test --no-run --json -o 'C:\suite' "$R19_PURE" > "$TMP/r23_posix_drv.json"
  )
fi
python3 -S - "$TMP" "$R22_REL_DIR" "$R23_WORKER" "$R23_CHECK_DRV" <<'PYEOF'
import json, os, subprocess, sys
tmp, rel_cwd, worker, check_drv = sys.argv[1:5]
for jname in ("r22_rel1.json", "r22_rel2.json"):
    d = json.load(open(os.path.join(tmp, jname)))
    assert d["ok"] is True, d
    b = d["binaries"][0]["binary"]
    assert os.path.isabs(b), f"expected absolute binary path, got {b!r}"
    assert subprocess.run([b, "0"], cwd=rel_cwd).returncode == 0
dn = json.load(open(os.path.join(tmp, "r23_rel_nat.json")))
assert dn["ok"] is True, dn
bn = dn["binaries"][0]["binary"]
assert os.path.isabs(bn), f"expected abs native CAS binary, got {bn!r}"
assert subprocess.run([bn, "0"], cwd=worker).returncode == 0
dw = json.load(open(os.path.join(tmp, "r23_rel_wasm.json")))
assert dw["ok"] is True, dw
bw = dw["binaries"][0]["binary"]
rw = dw["wasm_rt"]
assert os.path.isabs(bw), f"expected abs wasm CAS binary, got {bw!r}"
assert os.path.isabs(rw), f"expected abs wasm_rt, got {rw!r}"
if check_drv == "1":
    d = json.load(open(os.path.join(tmp, "r23_posix_drv.json")))
    assert d["ok"] is True, d
    b = d["binaries"][0]["binary"]
    assert os.path.isabs(b), f"expected abs path for POSIX C:\\suite, got {b!r}"
    assert subprocess.run([b, "0"], cwd=worker).returncode == 0
PYEOF
}

# C objects are cached alike by `pionc test`, `pionc test --no-run` and
# `pionc build`: unchanged ones are not compiled again, and an input the
# compiler does not list in its depfile never leaves an old one in use.
c_objects() {
CO_PKG="$TMP/c_objects_pkg"
CAS_CO="$TMP/cas_c_objects"
nr_seed_ccver "$CAS_CO"
mkdir -p "$CO_PKG/src"
wf > "$CO_PKG/pion.toml" <<'EOF'
[package]
name = "c_objects_pkg"
version = "0.1.0"

[link]
c_sources = ["one.c", "two.c"]
EOF
wf > "$CO_PKG/src/main.pion" <<'EOF'
extern "C" fn one() -> Int = "one"
extern "C" fn two() -> Int = "two"
fn main(w : World) -> Unit { io_println(w, unsafe { one() + two() }.to_string()) }
test "sum" (w : World) { io_println(w, unsafe { one() + two() }.to_string()) }
EOF
printf '#include "one.h"\nint one(void) { return ONE; }\n' > "$CO_PKG/one.c"
# Neither the compiler's own headers nor what mbedTLS, SQLite and zstd do with
# `asm`, `#`, `##` and `__has_include` keeps an object out of the cache.
wf > "$CO_PKG/two.c" <<'EOF'
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#ifdef __has_include
#define HAS_INCLUDE __has_include
#else
#define HAS_INCLUDE(x) 0
#endif
#if defined(NEVER) && HAS_INCLUDE(<no_such_header.h>) /* or __has_include() */
#include <no_such_header.h>
#endif
#define asm __asm__
#define STR(x) #x
#define JOIN(a, b) a##b
#define NOP(what) asm volatile("" STR(what) : : : "memory")
int JOIN(tw, o)(void) { NOP(); return 2; }
EOF
printf '#define ONE 1\n' > "$CO_PKG/one.h"
co_run() { # <want: "misses hits"> <what> <pionc args...>
  _want=$1
  _what=$2
  shift 2
  PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_CO" "$PIONC" "$@" "$CO_PKG" > "$TMP/co.out" 2> "$TMP/co.trace" || {
    cat "$TMP/co.out" "$TMP/co.trace" >&2
    exit 1
  }
  _got="$(grep -c 'cstub=.* MISS' "$TMP/co.trace" || true) $(grep -c 'cstub=.* HIT' "$TMP/co.trace" || true)"
  [ "$_got" = "$_want" ] || {
    echo "FAIL: $_what: C objects compiled and reused: $_got, want $_want" >&2
    cat "$TMP/co.trace" >&2
    exit 1
  }
}
co_run "2 0" "first --no-run" test --no-run --json
co_run "0 2" "second --no-run" test --no-run --json
co_run "0 2" "test after --no-run" test
printf '#define ONE 5\n' > "$CO_PKG/one.h"
co_run "1 1" "--no-run after a header change" test --no-run --json
[ "$("$(json_first_binary "$TMP/co.out")" 0)" = 7 ] || { echo "FAIL: --no-run used a stale C object" >&2; exit 1; }
co_run "0 2" "test after the header change" test

if [ "$(uname -s)" != "Linux" ] && [ "$(uname -s)" != "Darwin" ]; then
  return 0
fi
HI_PKG="$TMP/hidden_inputs_pkg"
mkdir -p "$HI_PKG/src" "$TMP/hidden_rsp"
wf > "$HI_PKG/pion.toml" <<EOF
[package]
name = "hidden_inputs_pkg"
version = "0.1.0"
[dependencies]
flagged = { path = "flagged" }

[link]
c_sources = ["data.c", "asm.c", "probe.c", "pch.c", "own.c", "shade.c", "spelled.c", "alias.c", "escaped.c", "pasted.c", "next.c"]
cc_flags = ["-Iinc1", "-Iinc2"]
EOF
mkdir -p "$HI_PKG/flagged/src"
wf > "$HI_PKG/flagged/pion.toml" <<EOF
[package]
name = "flagged"
version = "0.1.0"

[link]
c_sources = ["flagged.c"]
cc_flags = ["@$TMP/hidden_rsp/flags.rsp"]
EOF
wf > "$HI_PKG/flagged/src/lib.pion" <<'EOF'
extern "C" fn c_flagged() -> Int = "c_flagged"
pub fn flagged() -> Int { unsafe { c_flagged() } }
EOF
wf > "$HI_PKG/src/main.pion" <<'EOF'
import "flagged"
extern "C" fn c_data() -> Int = "c_data"
extern "C" fn c_asm() -> Int = "c_asm"
extern "C" fn c_probe() -> Int = "c_probe"
extern "C" fn c_pch() -> Int = "c_pch"
extern "C" fn c_own() -> Int = "c_own"
extern "C" fn c_shade() -> Int = "c_shade"
extern "C" fn c_spelled() -> Int = "c_spelled"
extern "C" fn c_alias() -> Int = "c_alias"
extern "C" fn c_escaped() -> Int = "c_escaped"
extern "C" fn c_pasted() -> Int = "c_pasted"
extern "C" fn c_next() -> Int = "c_next"
fn values() -> String {
  "values " + unsafe { c_data() }.to_string() + unsafe { c_asm() }.to_string() +
    unsafe { c_probe() }.to_string() + unsafe { c_pch() }.to_string() + flagged::flagged().to_string() +
    unsafe { c_own() }.to_string() + unsafe { c_shade() }.to_string() +
    unsafe { c_spelled() }.to_string() + unsafe { c_alias() }.to_string() +
    unsafe { c_escaped() }.to_string() + unsafe { c_pasted() }.to_string() +
    unsafe { c_next() }.to_string()
}
fn main(w : World) -> Unit { io_println(w, values()) }
test "values" (w : World) { io_println(w, values()) }
EOF
if [ "$(uname -s)" = "Darwin" ]; then
  _sec=".const_data"; _end=".text"; _us="_"
else
  _sec=".pushsection .rodata"; _end=".popsection"; _us=""
fi
for _k in data asm; do
  _op='.incbin'
  [ "$_k" = data ] || _op='.include'
  printf '__asm__("%s\\n%sblob_%s:\\n%s \\"%s\\"\\n%s\\n");\nextern const unsigned char blob_%s[];\nint c_%s(void) { return blob_%s[0]; }\n' \
    "$_sec" "$_us" "$_k" "$_op" "$HI_PKG/$_k.in" "$_end" "$_k" "$_k" "$_k" > "$HI_PKG/$_k.c"
done
printf '#if __has_include("made.h")\n#include "made.h"\n#else\n#define MADE 7\n#endif\nint c_probe(void) { return MADE; }\n' > "$HI_PKG/probe.c"
# `.incbin` put together by macros of a header, and a macro for `__has_include`.
printf '#define S_(x) #x\n#define S(x) S_(x)\n#define J(a, b) a##b\n#define A __asm__\n#define BLOB(f) A("%s\\n%sblob_spelled:\\n" S(J(.in, cbin)) " \\"" f "\\"\\n%s\\n")\n#define HAS __has_include\n' \
  "$_sec" "$_us" "$_end" > "$HI_PKG/macros.h"
printf '#include "macros.h"\nBLOB("%s");\nextern const unsigned char blob_spelled[];\nint c_spelled(void) { return blob_spelled[0]; }\n' \
  "$HI_PKG/data.in" > "$HI_PKG/spelled.c"
printf '#include "macros.h"\n#if HAS("alias_made.h")\n#include "alias_made.h"\n#else\n#define ALIASED 7\n#endif\nint c_alias(void) { return ALIASED; }\n' > "$HI_PKG/alias.c"
# Escapes that spell `.incbin`, and `__has_include` pasted by a macro of libc.
printf '__asm__("%s\\n%sblob_escaped:\\n.\\incbin \\"%s\\"\\n%s\\n");\nextern const unsigned char blob_escaped[];\nint c_escaped(void) { return blob_escaped[0]; }\n' \
  "$_sec" "$_us" "$HI_PKG/data.in" "$_end" > "$HI_PKG/escaped.c"
printf '#include <sys/cdefs.h>\n#if L\047"\047 == 34 && __CONCAT(__ha, s_include)("pasted_made.h")\n#include "pasted_made.h"\n#else\n#define PASTED 7\n#endif\nint c_pasted(void) { return PASTED; }\n' > "$HI_PKG/pasted.c"
printf '#include <sys/cdefs.h>\n#if __CONCAT(__, has_include_next)("next_made.h")\n#include "next_made.h"\n#else\n#define NEXT 7\n#endif\nint c_next(void) { return NEXT; }\n' > "$HI_PKG/next.c"
printf '#include "pch.h"\nint c_pch(void) { return PCH; }\n' > "$HI_PKG/pch.c"
printf 'int c_flagged(void) { return FLAG; }\n' > "$HI_PKG/flagged/flagged.c"
# A header of the package that is named like one of the compiler's.
printf '#if __has_include("own_made.h")\n#include "own_made.h"\n#else\n#define OWN 7\n#endif\n' > "$HI_PKG/stdint.h"
printf '#include "stdint.h"\nint c_own(void) { return OWN; }\n' > "$HI_PKG/own.c"
# A header that appears in an earlier `-I` directory.
mkdir -p "$HI_PKG/inc1" "$HI_PKG/inc2"
printf '#define SHADE 7\n' > "$HI_PKG/inc2/shade.h"
printf '#include <shade.h>\nint c_shade(void) { return SHADE; }\n' > "$HI_PKG/shade.c"
hidden_inputs() { # <digit>
  printf "\\00$1" > "$HI_PKG/data.in"
  printf '.byte %s\n' "$1" > "$HI_PKG/asm.in"
  printf '#define PCH %s\n' "$1" > "$HI_PKG/pch.h"
  printf -- '-DFLAG=%s\n' "$1" > "$TMP/hidden_rsp/flags.rsp"
  if [ "$1" != 7 ]; then
    printf '#define MADE %s\n' "$1" > "$HI_PKG/made.h"
    printf '#define OWN %s\n' "$1" > "$HI_PKG/own_made.h"
    printf '#define SHADE %s\n' "$1" > "$HI_PKG/inc1/shade.h"
    printf '#define ALIASED %s\n' "$1" > "$HI_PKG/alias_made.h"
    printf '#define PASTED %s\n' "$1" > "$HI_PKG/pasted_made.h"
    printf '#define NEXT %s\n' "$1" > "$HI_PKG/next_made.h"
  fi
  # GCC loads `pch.h.gch` for `#include "pch.h"` and lists neither.
  if [ "$(uname -s)" = "Linux" ] && command -v gcc > /dev/null 2>&1; then
    gcc -O0 -x c-header "$HI_PKG/pch.h" -o "$HI_PKG/pch.h.gch"
  fi
}
hidden_values() { # <digit>: `pionc build` and `pionc test` both see it
  nr_seed_ccver "$TMP/cas_hidden"
  PION_CACHE_DIR="$TMP/cas_hidden" "$PIONC" build -o "$TMP/hidden_bin" "$HI_PKG" > "$TMP/hidden_build.out" 2>&1 || { cat "$TMP/hidden_build.out" >&2; exit 1; }
  "$TMP/hidden_bin" > "$TMP/hidden.out"
  PION_CACHE_DIR="$TMP/cas_hidden" "$PIONC" test "$HI_PKG" >> "$TMP/hidden.out" 2>&1 || { cat "$TMP/hidden.out" >&2; exit 1; }
  [ "$(grep -c "values [0-9]" "$TMP/hidden.out")" = 2 ] || { cat "$TMP/hidden.out" >&2; exit 1; }
  # One digit per input, each reported by its name.
  _bad=0
  _pos=0
  for _name in .incbin .include __has_include precompiled-header @file package-header-named-like-a-system-one earlier-include-dir .incbin-spelled-by-macros macro-for-__has_include .incbin-spelled-with-escapes pasted-__has_include pasted-__has_include_next; do
    _pos=$((_pos + 1))
    [ "$(sed -n 's/.*values \([0-9][0-9]*\).*/\1/p' "$TMP/hidden.out" | cut -c$_pos | tr -d '\n')" = "$1$1" ] || {
      echo "FAIL: $_name: build or test used a C object compiled from old inputs" >&2
      _bad=1
    }
  done
  [ "$_bad" = 0 ] || { cat "$TMP/hidden.out" >&2; exit 1; }
}
hidden_inputs 7
hidden_values 7
hidden_inputs 6
hidden_values 6

# A compiler behind a script is asked too, and its headers are known.
printf '#!/bin/sh\nexec %s "$@"\n' "${CC:-cc}" > "$TMP/wrapped_cc"
chmod +x "$TMP/wrapped_cc"
(
  export CC="$TMP/wrapped_cc"
  co_run "2 0" "first --no-run with a wrapped compiler" test --no-run --json
  co_run "0 2" "second --no-run with a wrapped compiler" test --no-run --json
)
}

late_c_inputs() {
# A header that `__has_include` did not find turns up in a dependency: made in
# place, or brought by the next revision of a git dependency.
late_pkg() { # <dir> <name> <dependency line>
  mkdir -p "$1/src"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n%s\n' "$2" "$3" > "$1/pion.toml"
}
late_lib() { # <dir> <name>
  late_pkg "$1" "$2" '
[link]
c_sources = ["opt.c"]'
  printf '#if __has_include("opt.h")\n#include "opt.h"\n#else\n#define OPT 7\n#endif\nint c_%s(void) { return OPT; }\n' "$2" > "$1/opt.c"
  printf 'extern "C" fn c_%s() -> Int = "c_%s"\npub fn %s() -> Int { unsafe { c_%s() } }\n' "$2" "$2" "$2" "$2" > "$1/src/lib.pion"
}
late_app() { # <dep> <dependency line>
  late_pkg "$TMP/late_$1_app" "late_$1_app" "[dependencies]
$2"
  printf 'import "%s"\nfn main(w : World) -> Unit { io_println(w, "opt " + %s::%s().to_string()) }\ntest "opt" (w : World) { io_println(w, "opt " + %s::%s().to_string()) }\n' \
    "$1" "$1" "$1" "$1" "$1" > "$TMP/late_$1_app/src/main.pion"
}
late_value() { # <dep> <want>: `run`, `build` and `test` see it
  for _cmd in run build test; do
    # Each command has a cache of its own, so none uses what another compiled.
    export PION_CACHE_DIR="$TMP/cas_late_$1_$_cmd"
    nr_seed_ccver "$PION_CACHE_DIR"
    case $_cmd in
      build) "$PIONC" build -o "$TMP/late_bin_$1_$_cmd" "$TMP/late_$1_app" > "$TMP/late.out" 2>&1 && "$TMP/late_bin_$1_$_cmd" >> "$TMP/late.out" ;;
      *) "$PIONC" $_cmd "$TMP/late_$1_app" > "$TMP/late.out" 2>&1 ;;
    esac || { cat "$TMP/late.out" >&2; exit 1; }
    grep -q "opt $2" "$TMP/late.out" || {
      echo "FAIL: __has_include in a $1: $_cmd used a stale C object, want $2" >&2
      cat "$TMP/late.out" >&2
      exit 1
    }
  done
}
late_path_case() (
  TMP="$TMP_DIR/late_path"
  mkdir -p "$TMP"
  export PION_DEP_CACHE_DIR="$TMP/late_deps"
  late_lib "$TMP/late_lib" path_dep
  late_app path_dep 'path_dep = { path = "../late_lib" }'
  late_value path_dep 7
  printf '#define OPT 5\n' > "$TMP/late_lib/opt.h"
  late_value path_dep 5
)
late_git_case() (
  TMP="$TMP_DIR/late_git"
  mkdir -p "$TMP"
  export PION_DEP_CACHE_DIR="$TMP/late_deps"
  late_git() { git -c user.email=test@example.com -c user.name=Test -C "$TMP/late_repo" "$@"; }
  late_lib "$TMP/late_repo" git_dep
  late_git init -q
  for _opt in 7 5; do
    [ "$_opt" = 7 ] || printf '#define OPT %s\n' "$_opt" > "$TMP/late_repo/opt.h"
    late_git add .
    late_git commit -q -m "opt $_opt"
    late_app git_dep "git_dep = { git = \"file://$TMP/late_repo\", rev = \"$(late_git rev-parse HEAD)\" }
[native]
allow_deps = [\"git_dep\"]"
    late_value git_dep "$_opt"
  done
)
late_env_case() (
  # The compiler, not `pionc`, says where it looks: a header that turns up in an
  # earlier directory of `CPATH` is seen too.
  TMP="$TMP_DIR/late_env_tmp"
  mkdir -p "$TMP/cpath1" "$TMP/cpath2"
  export CPATH="$TMP/cpath1:$TMP/cpath2"
  late_lib "$TMP/late_env" env_dep
  printf '#include <opt_env.h>\nint c_env_dep(void) { return OPT; }\n' > "$TMP/late_env/opt.c"
  late_app env_dep 'env_dep = { path = "../late_env" }'
  printf '#define OPT 7\n' > "$TMP/cpath2/opt_env.h"
  late_value env_dep 7
  printf '#define OPT 5\n' > "$TMP/cpath1/opt_env.h"
  late_value env_dep 5
)
run_late_subcases() (
  _lc_max="$(nr_group_max)"
  if [ "${_nr_in_parallel:-0}" = "1" ] || [ "$_lc_max" -le 1 ]; then
    late_path_case
    late_git_case
    late_env_case
    return 0
  fi
  _lc_pids=""
  _lc_names=""
  _lc_running=0
  _lc_rc=0
  _lc_cleanup() {
    for _p in $_lc_pids; do kill "$_p" 2>/dev/null || true; done
    for _p in $_lc_pids; do wait "$_p" 2>/dev/null || true; done
  }
  _lc_reap_one() {
    set -- $_lc_pids
    _p="$1"
    shift
    _lc_pids="$*"
    set -- $_lc_names
    _n="$1"
    shift
    _lc_names="$*"
    _st=0
    wait "$_p" || _st=$?
    _lc_running=$((_lc_running - 1))
    [ -f "$TMP_DIR/${_n}.log" ] && cat "$TMP_DIR/${_n}.log"
    _code="$(cat "$TMP_DIR/${_n}.rc" 2>/dev/null || echo missing)"
    if [ "$_st" -ne 0 ] || [ "$_code" != "0" ]; then
      echo "FAIL: test_norun_and_dep_cache $_n (wait=$_st, status=$_code)" >&2
      _lc_rc=1
    fi
  }
  trap '_lc_cleanup' EXIT
  trap '_lc_cleanup; exit 1' HUP INT TERM
  for _lc_fn in late_git_case late_path_case late_env_case; do
    while [ "$_lc_running" -ge "$_lc_max" ]; do
      _lc_reap_one
    done
    (
      set -eu
      _lc_rc_file="$TMP_DIR/${_lc_fn}.rc"
      trap 'echo $? > "$_lc_rc_file"' EXIT
      trap 'exit 1' HUP INT TERM
      ( "$_lc_fn" )
    ) >"$TMP_DIR/${_lc_fn}.log" 2>&1 &
    _lc_pids="${_lc_pids:+$_lc_pids }$!"
    _lc_names="${_lc_names:+$_lc_names }$_lc_fn"
    _lc_running=$((_lc_running + 1))
  done
  while [ "$_lc_running" -gt 0 ]; do
    _lc_reap_one
  done
  trap - EXIT HUP INT TERM
  return "$_lc_rc"
)
run_late_subcases
}

nr_group_max() {
  if [ -n "${PION_E2E_GROUP_JOBS:-}" ]; then
    echo "$PION_E2E_GROUP_JOBS"
    return 0
  fi
  if [ "$(uname -s)" = Darwin ]; then
    _n="$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1)"
    _m=3
  else
    _n="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
    _m=2
  fi
  [ "$_n" -lt "$_m" ] && _m="$_n"
  [ "$_m" -ge 1 ] || _m=1
  echo "$_m"
}

run_groups() {
  _rg_max="$(nr_group_max)"
  if [ "$_rg_max" -le 1 ]; then
    for _rg_fn in "$@"; do
      _rg_dir="$TMP_DIR/grp_${_rg_fn}"
      mkdir -p "$_rg_dir/cas"
      nr_seed_ccver "$_rg_dir/cas"
      (
        TMP_DIR="$_rg_dir"
        TMP="$_rg_dir"
        export PION_CACHE_DIR="$_rg_dir/cas"
        "$_rg_fn"
      )
    done
    return 0
  fi
  _rg_pids=""
  _rg_names=""
  _rg_running=0
  _rg_rc=0
  _rg_cleanup() {
    for _p in $_rg_pids; do kill "$_p" 2>/dev/null || true; done
    for _p in $_rg_pids; do wait "$_p" 2>/dev/null || true; done
  }
  trap '_rg_cleanup; rm -rf "$TMP_DIR"' EXIT
  trap '_rg_cleanup; exit 1' HUP INT TERM
  _rg_reap_one() {
    set -- $_rg_pids
    _r_pid="$1"
    shift
    _rg_pids="$*"
    set -- $_rg_names
    _r_name="$1"
    shift
    _rg_names="$*"
    _r_st=0
    wait "$_r_pid" || _r_st=$?
    _rg_running=$((_rg_running - 1))
    [ -f "$TMP_DIR/grp_${_r_name}.log" ] && cat "$TMP_DIR/grp_${_r_name}.log"
    _r_code="$(cat "$TMP_DIR/grp_${_r_name}.rc" 2>/dev/null || echo missing)"
    if [ "$_r_st" -ne 0 ] || [ "$_r_code" != "0" ]; then
      echo "FAIL: test_norun_and_dep_cache group $_r_name (wait=$_r_st, status=$_r_code)" >&2
      _rg_rc=1
    fi
  }
  for _rg_fn in "$@"; do
    while [ "$_rg_running" -ge "$_rg_max" ]; do
      _rg_reap_one
    done
    _rg_dir="$TMP_DIR/grp_${_rg_fn}"
    mkdir -p "$_rg_dir/cas"
    nr_seed_ccver "$_rg_dir/cas"
    (
      set -eu
      TMP_DIR="$_rg_dir"
      TMP="$_rg_dir"
      _nr_in_parallel=1
      export PION_CACHE_DIR="$_rg_dir/cas"
      _rg_rc_file="${_rg_dir}.rc"
      trap 'echo $? > "$_rg_rc_file"' EXIT
      trap 'exit 1' HUP INT TERM
      ( "$_rg_fn" )
    ) >"$TMP_DIR/grp_${_rg_fn}.log" 2>&1 &
    _rg_pids="${_rg_pids:+$_rg_pids }$!"
    _rg_names="${_rg_names:+$_rg_names }$_rg_fn"
    _rg_running=$((_rg_running + 1))
  done
  while [ "$_rg_running" -gt 0 ]; do
    _rg_reap_one
  done
  trap 'rm -rf "$TMP_DIR"' EXIT
  trap - HUP INT TERM
  return "$_rg_rc"
}

# Keep every cold/warm sequence together:
# - norun_core_group: no_run (sections 1-4) -> testbin_restore (shares PKG1)
# - dep_cache_group: init_dep_fixtures -> dep_cache_core (section 5) -> shared_cache (shares APP_GIT, REG_REPO, PKG1, WS/pkg_a, P_GOOD, P_BAD)
# - norun_files_group (section 4b), link_inputs (incl. R18-3), link_invalidation, c_objects, link_directives, late_c_inputs are independent.
norun_core_group() {
  no_run
  testbin_restore
}

dep_cache_group() {
  init_dep_fixtures
  dep_cache_core
  shared_cache
}

PAYLOAD_DIR="$TMP_DIR/payload"
mkdir -p "$PAYLOAD_DIR"
printf 'int payload_val(void) { return 7; }\n' > "$PAYLOAD_DIR/payload7.c"
printf 'int payload_val(void) { return 8; }\n' > "$PAYLOAD_DIR/payload8.c"
cc -c "$PAYLOAD_DIR/payload7.c" -o "$PAYLOAD_DIR/payload7.o"
cc -c "$PAYLOAD_DIR/payload8.c" -o "$PAYLOAD_DIR/payload8.o"
run_groups link_invalidation c_objects late_c_inputs link_inputs norun_core_group dep_cache_group link_directives norun_files_group
echo "[PASS] test_norun_and_dep_cache e2e: --no-run, -o, wasm32, keep_keys, PION_DEP/GIT/REGISTRY_CACHE_DIR, pins symlink warning"
