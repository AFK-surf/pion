#!/bin/sh
# End-to-end verification for `pionc test --release` / `--dev`:
#   1. `--help` lists `[--release|--dev]` on `pionc test`; `--release --dev` is
#      rejected with valid JSON error under `--json`.
#   2. Bare `.pion` file (native + wasm32 if `node` exists): `debug_assert(false)`
#      fails in default/`--dev` and passes in `--release` on a shared CAS, while
#      explicit `panic`/`abort` still fails in `--release`.
#   3. 0-dep workspace package: `testmeta` (`testsrc_v2`) strictly isolates dev
#      and `--release` runs (no cross-mode HIT), and warm `--release` gets HIT.
#   4. Multi-package workspace with `[link] c_sources`: `pionc build --release`
#      populates dependency `.o` and `-O3` `cstub_*.o` that `pionc test --release`
#      reuses with 100% CAS HIT, while `--dev` stays isolated without `-O3`.
#   5. Parallel (`--deps --jobs 2`) and serial (`--deps --jobs 1`) `--release`
#      runs produce identical results with zero leaked `.ssa.tmp.*` files.
#
# Usage: sh tests/e2e/test_release/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL (test_release): $*" >&2
  exit 1
}

assert_no_tmp_ssa() {
  cas_d="$1"
  found="$(find "$cas_d" \( -name '*.ssa.tmp.*' -o -path '*/ws_stage/*' \) 2>/dev/null || true)"
  if [ -n "$found" ]; then
    fail "leaked temp SSA or ws_stage files in $cas_d: $found"
  fi
}

echo "=== E2E: pionc test --release / --dev ==="

# ----------------------------------------------------------------------------
# 1. --help and mutual exclusion
# ----------------------------------------------------------------------------
"$PIONC" --help > "$TMP_DIR/help.txt"
grep -Fq "pionc test [--release|--dev]" "$TMP_DIR/help.txt" || fail "--help missing [--release|--dev] on pionc test"

set +e
"$PIONC" test --release --dev --json "$TMP_DIR" > "$TMP_DIR/mutex.json" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "--release --dev must exit non-zero"
python3 -S - "$TMP_DIR/mutex.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is False, d
assert "mutually exclusive" in d.get("error", ""), d
PY

# ----------------------------------------------------------------------------
# 2. Bare .pion file: debug_assert vs panic + dev/release CAS isolation
# ----------------------------------------------------------------------------
cat > "$TMP_DIR/bare_test.pion" <<'EOF'
test "dbg_only" {
  debug_assert(false, "should_trip_in_dev_only")
}
test "always_ok" {
  let xs = ["alpha", "beta", "gamma"]
  let mut n = 0
  let mut i = 0
  while i < 200 {
    let s = xs[i % 3]
    n = n + s.length()
    i = i + 1
  }
  if n != 933 {
    panic("unexpected length sum")
  }
}
test "always_fail" {
  panic("explicit_panic_must_remain_in_release")
}
EOF

CAS_BARE="$TMP_DIR/cas_bare"
mkdir -p "$CAS_BARE"

set +e
PION_CACHE_DIR="$CAS_BARE" "$PIONC" test --filter dbg_only --json "$TMP_DIR/bare_test.pion" > "$TMP_DIR/bare_dev.json"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "bare default test must fail on debug_assert(false)"

PION_CACHE_DIR="$CAS_BARE" "$PIONC" test --release --filter dbg_only --json "$TMP_DIR/bare_test.pion" > "$TMP_DIR/bare_rel.json"
python3 -S - "$TMP_DIR/bare_rel.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY

# Re-running --dev on the same CAS must NOT reuse the release testbin.
set +e
PION_CACHE_DIR="$CAS_BARE" "$PIONC" test --dev --filter dbg_only --json "$TMP_DIR/bare_test.pion" > "$TMP_DIR/bare_dev2.json"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "bare --dev rerun must still fail on debug_assert(false)"

# Explicit panic failure must still fail in --release.
set +e
PION_CACHE_DIR="$CAS_BARE" "$PIONC" test --release --filter always_fail --json "$TMP_DIR/bare_test.pion" > "$TMP_DIR/bare_rel_fail.json"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "bare --release must still fail on explicit panic"

PION_CACHE_DIR="$CAS_BARE" "$PIONC" test --release --filter always_ok --json "$TMP_DIR/bare_test.pion" > "$TMP_DIR/bare_rel_ok.json"
python3 -S - "$TMP_DIR/bare_rel_ok.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1, d
PY

if command -v node >/dev/null 2>&1; then
  set +e
  PION_CACHE_DIR="$CAS_BARE" "$PIONC" test --target wasm32 --filter dbg_only --json "$TMP_DIR/bare_test.pion" > "$TMP_DIR/wasm_dev.json"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "wasm32 dev test must fail on debug_assert(false)"

  PION_CACHE_DIR="$CAS_BARE" "$PIONC" test --release --target wasm32 --filter dbg_only --json "$TMP_DIR/bare_test.pion" > "$TMP_DIR/wasm_rel.json"
  python3 -S - "$TMP_DIR/wasm_rel.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1, d
PY

  set +e
  PION_CACHE_DIR="$CAS_BARE" "$PIONC" test --dev --target wasm32 --filter dbg_only --json "$TMP_DIR/bare_test.pion" > "$TMP_DIR/wasm_dev2.json"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "wasm32 --dev rerun must not reuse release wasm testbin"
fi

# ----------------------------------------------------------------------------
# 3. 0-dep workspace package: testmeta strict dev/release isolation + warm HIT
# ----------------------------------------------------------------------------
ZERO_PKG="$TMP_DIR/zero_pkg"
mkdir -p "$ZERO_PKG/src"
cat > "$ZERO_PKG/pion.toml" <<'EOF'
[package]
name = "zero_pkg"
version = "0.1.0"
EOF
cat > "$ZERO_PKG/src/lib.pion" <<'EOF'
pub fn get_val() -> Int { 42 }
EOF
cat > "$ZERO_PKG/src/lib_test.pion" <<'EOF'
test "zero_dbg" {
  debug_assert(false, "zero_pkg_dev_only")
  if get_val() != 42 {
    panic("val mismatch")
  }
}
EOF

CAS_ZERO="$TMP_DIR/cas_zero"
mkdir -p "$CAS_ZERO"

set +e
PION_CACHE_DIR="$CAS_ZERO" "$PIONC" test --json "$ZERO_PKG" > "$TMP_DIR/z_dev1.json"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "0-dep pkg dev test must fail on debug_assert(false)"
python3 -S - "$TMP_DIR/z_dev1.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is False and d.get("failed") == 1, d
PY

PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_ZERO" "$PIONC" test --release --json "$ZERO_PKG" > "$TMP_DIR/z_rel1.json" 2> "$TMP_DIR/z_rel1.trace"
python3 -S - "$TMP_DIR/z_rel1.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY

# Warm --release rerun must hit testmeta!
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_ZERO" "$PIONC" test --release --json "$ZERO_PKG" > "$TMP_DIR/z_rel2.json" 2> "$TMP_DIR/z_rel2.trace"
if ! grep -q "testmeta=zero_pkg HIT" "$TMP_DIR/z_rel2.trace"; then
  cat "$TMP_DIR/z_rel2.trace" >&2
  fail "warm --release rerun must hit testmeta"
fi

# Dev rerun on same CAS must still fail (zero cross-mode testmeta pollution)!
set +e
PION_CACHE_DIR="$CAS_ZERO" "$PIONC" test --dev --json "$ZERO_PKG" > "$TMP_DIR/z_dev2.json"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "0-dep pkg --dev rerun must not hit release testmeta"
python3 -S - "$TMP_DIR/z_dev2.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is False and d.get("failed") == 1, d
PY
assert_no_tmp_ssa "$CAS_ZERO"

# ----------------------------------------------------------------------------
# 4. Multi-package workspace: share dep .o and -O3 cstub .o with build --release
# ----------------------------------------------------------------------------
WS="$TMP_DIR/ws"
mkdir -p "$WS/dep/src" "$WS/dep/csrc" "$WS/app/src"
cat > "$WS/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"

[link]
c_sources = ["csrc/opt_probe.c"]
EOF
cat > "$WS/dep/csrc/opt_probe.c" <<'EOF'
#include <stdint.h>
int64_t tr_c_is_optimized(void) {
#ifdef __OPTIMIZE__
  return 1;
#else
  return 0;
#endif
}
EOF
cat > "$WS/dep/src/lib.pion" <<'EOF'
extern "C" fn tr_c_is_optimized() -> Int64
pub fn c_is_opt() -> Int64 { unsafe { tr_c_is_optimized() } }
fn dep_dup_a(x : Int) -> Int {
  let mut acc = x
  let mut i = 0
  while i < 5 {
    acc = acc + i * 3 + 1
    i = i + 1
  }
  acc
}
fn dep_dup_b(x : Int) -> Int {
  let mut acc = x
  let mut i = 0
  while i < 5 {
    acc = acc + i * 3 + 1
    i = i + 1
  }
  acc
}
pub fn dep_work(s : String) -> Int {
  let t = s
  debug_assert(false, "dep_dev_assert")
  t.length() + dep_dup_a(1) - dep_dup_b(1)
}
EOF
cat > "$WS/dep/src/dep_test.pion" <<'EOF'
test "dep_rel_check" {
  if dep_work("hello") != 5 {
    panic("dep_work mismatch")
  }
  if c_is_opt() != 1L {
    panic("c_sources not optimized under --release")
  }
}
test "dep_dev_opt_check" {
  if c_is_opt() != 0L {
    panic("c_sources unexpectedly optimized under --dev")
  }
}
EOF

cat > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
cat > "$WS/app/src/main.pion" <<'EOF'
import "dep"
pub fn main() -> Int {
  if dep::c_is_opt() == 1L && dep::dep_work("hi") == 2 { 0 } else { 1 }
}
EOF
cat > "$WS/app/src/app_test.pion" <<'EOF'
test "app_rel_check" {
  if dep::dep_work("pion") != 4 {
    panic("app dep_work mismatch")
  }
  if dep::c_is_opt() != 1L {
    panic("app c_is_opt mismatch")
  }
}
EOF

CAS_WS="$TMP_DIR/cas_ws"
mkdir -p "$CAS_WS"

# Build --release first to warm dep .o and cstub .o in CAS.
PION_CACHE_DIR="$CAS_WS" "$PIONC" build --release "$WS/app" -o "$TMP_DIR/app_rel_bin"
"$TMP_DIR/app_rel_bin"

# Now `pionc test --release` must hit BOTH dep .o AND cstub .o from `build --release`!
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_WS" "$PIONC" test --release --json "$WS/app" > "$TMP_DIR/ws_rel.json" 2> "$TMP_DIR/ws_rel.trace"
python3 -S - "$TMP_DIR/ws_rel.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY
if ! grep -q "\[cas\] pkg=dep HIT" "$TMP_DIR/ws_rel.trace"; then
  cat "$TMP_DIR/ws_rel.trace" >&2
  fail "test --release must HIT dep .o from build --release"
fi
if ! grep -q "\[cas\] cstub=.*opt_probe.c HIT" "$TMP_DIR/ws_rel.trace"; then
  cat "$TMP_DIR/ws_rel.trace" >&2
  fail "test --release must HIT cstub .o from build --release"
fi

# Dev run on the same CAS must stay isolated (dep_work trips debug_assert(false),
# and dep's c_sources compiles without -O3 so c_is_opt() == 0L).
set +e
PION_CACHE_DIR="$CAS_WS" "$PIONC" test --dev --json "$WS/app" > "$TMP_DIR/ws_dev.json"
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "ws --dev must fail on dep_work debug_assert(false)"
python3 -S - "$TMP_DIR/ws_dev.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is False and d.get("failed") == 1, d
PY

PION_CACHE_DIR="$CAS_WS" "$PIONC" test --dev --filter dep_dev_opt_check --json "$WS/dep" > "$TMP_DIR/dep_dev_opt.json"
python3 -S - "$TMP_DIR/dep_dev_opt.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY

# ----------------------------------------------------------------------------
# 5. Parallel (--deps --jobs 2) vs serial (--deps --jobs 1) on fresh CAS
# ----------------------------------------------------------------------------
CAS_PAR="$TMP_DIR/cas_par"
CAS_SER="$TMP_DIR/cas_ser"
mkdir -p "$CAS_PAR" "$CAS_SER"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --release --deps --filter rel_check --jobs 2 --json "$WS/app" > "$TMP_DIR/par.json"
PION_CACHE_DIR="$CAS_SER" "$PIONC" test --release --deps --filter rel_check --jobs 1 --json "$WS/app" > "$TMP_DIR/ser.json"
cmp "$TMP_DIR/par.json" "$TMP_DIR/ser.json" || fail "parallel and serial --release --deps JSON outputs differ"
python3 -S - "$TMP_DIR/par.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 2 and d["failed"] == 0, d
PY
assert_no_tmp_ssa "$CAS_PAR"
assert_no_tmp_ssa "$CAS_SER"

# ----------------------------------------------------------------------------
# 6. PION_J2_DISABLE byte-for-byte CAS parity (build --release == test --release),
#    --isolate --release, multi-manifest dirs, and workspace wasm32 --release
# ----------------------------------------------------------------------------
extract_dep_obj() {
  cas_d="$1"
  trace_f="$2"
  pref="$(python3 -S - "$trace_f" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
m = re.search(r"\[cas\] pkg=dep (?:MISS|HIT) key=(p?[0-9a-f]+)", txt)
assert m, txt
print(m.group(1))
PY
)"
  matches="$(ls "$cas_d/obj/${pref}"*.o 2>/dev/null || true)"
  [ -n "$matches" ] || fail "missing dep .o for prefix $pref in $cas_d/obj"
  printf '%s\n' "$matches" | head -n 1
}

CAS_J2_DEF="$TMP_DIR/cas_j2_def"
CAS_J2_T_ALL="$TMP_DIR/cas_j2_t_all"
CAS_J2_B_ALL="$TMP_DIR/cas_j2_b_all"
CAS_J2_T_DEDUP="$TMP_DIR/cas_j2_t_dedup"
CAS_J2_B_DEDUP="$TMP_DIR/cas_j2_b_dedup"
mkdir -p "$CAS_J2_DEF" "$CAS_J2_T_ALL" "$CAS_J2_B_ALL" "$CAS_J2_T_DEDUP" "$CAS_J2_B_DEDUP"

PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_J2_DEF" "$PIONC" test --release --json "$WS/app" > /dev/null 2> "$TMP_DIR/j2_def.trace"
DEP_OBJ_DEF="$(extract_dep_obj "$CAS_J2_DEF" "$TMP_DIR/j2_def.trace")"

PION_J2_DISABLE=all PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_J2_T_ALL" "$PIONC" test --release --json "$WS/app" > /dev/null 2> "$TMP_DIR/j2_t_all.trace"
PION_J2_DISABLE=all PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_J2_B_ALL" "$PIONC" build --release "$WS/app" -o "$TMP_DIR/app_j2_all_bin" 2> "$TMP_DIR/j2_b_all.trace"
DEP_OBJ_T_ALL="$(extract_dep_obj "$CAS_J2_T_ALL" "$TMP_DIR/j2_t_all.trace")"
DEP_OBJ_B_ALL="$(extract_dep_obj "$CAS_J2_B_ALL" "$TMP_DIR/j2_b_all.trace")"
cmp "$DEP_OBJ_T_ALL" "$DEP_OBJ_B_ALL" || fail "PION_J2_DISABLE=all dep .o differs between test --release and build --release"

PION_J2_DISABLE=ssa_dedup PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_J2_T_DEDUP" "$PIONC" test --release --json "$WS/app" > /dev/null 2> "$TMP_DIR/j2_t_dedup.trace"
PION_J2_DISABLE=ssa_dedup PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_J2_B_DEDUP" "$PIONC" build --release "$WS/app" -o "$TMP_DIR/app_j2_dedup_bin" 2> "$TMP_DIR/j2_b_dedup.trace"
DEP_OBJ_T_DEDUP="$(extract_dep_obj "$CAS_J2_T_DEDUP" "$TMP_DIR/j2_t_dedup.trace")"
DEP_OBJ_B_DEDUP="$(extract_dep_obj "$CAS_J2_B_DEDUP" "$TMP_DIR/j2_b_dedup.trace")"
cmp "$DEP_OBJ_T_DEDUP" "$DEP_OBJ_B_DEDUP" || fail "PION_J2_DISABLE=ssa_dedup dep .o differs between test --release and build --release"
if cmp -s "$DEP_OBJ_DEF" "$DEP_OBJ_T_DEDUP"; then
  fail "PION_J2_DISABLE=ssa_dedup did not change dep .o under test --release"
fi
# Subsequent build --release with PION_J2_DISABLE=ssa_dedup hits the exact dep .o populated by test --release.
PION_J2_DISABLE=ssa_dedup PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_J2_T_DEDUP" "$PIONC" build --release "$WS/app" -o "$TMP_DIR/app_j2_hit_bin" 2> "$TMP_DIR/j2_hit.trace"
if ! grep -q "\[cas\] pkg=dep HIT" "$TMP_DIR/j2_hit.trace"; then
  cat "$TMP_DIR/j2_hit.trace" >&2
  fail "build --release with PION_J2_DISABLE=ssa_dedup must HIT dep .o populated by test --release"
fi
"$TMP_DIR/app_j2_hit_bin"

# --isolate --release and multi-manifest directory invocation
PION_CACHE_DIR="$CAS_WS" "$PIONC" test --release --isolate --json "$ZERO_PKG" "$WS/app" > "$TMP_DIR/multi_iso.json"
python3 -S - "$TMP_DIR/multi_iso.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 2 and d["failed"] == 0, d
PY

if command -v node >/dev/null 2>&1; then
  PION_CACHE_DIR="$CAS_ZERO" "$PIONC" test --release --target wasm32 --json "$ZERO_PKG" > "$TMP_DIR/ws_wasm_rel.json"
  python3 -S - "$TMP_DIR/ws_wasm_rel.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY
  set +e
  PION_CACHE_DIR="$CAS_ZERO" "$PIONC" test --dev --target wasm32 --json "$ZERO_PKG" > "$TMP_DIR/ws_wasm_dev.json"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "workspace wasm32 --dev must still fail on debug_assert(false)"
fi
assert_no_tmp_ssa "$CAS_WS"
assert_no_tmp_ssa "$CAS_J2_T_ALL"
assert_no_tmp_ssa "$CAS_J2_T_DEDUP"

# ----------------------------------------------------------------------------
# 6. Builtin assert: kept in --release, lazy msg, dynamic msg, user shadowing,
#    and wasm32 (including --wasm-trap-panic)
# ----------------------------------------------------------------------------
cat > "$TMP_DIR/assert_test.pion" <<'EOF'
fn bump_msg(hits : Array[Int]) -> String {
  hits[0] = hits[0] + 1
  "should-not-run"
}
fn dyn_msg(n : Int) -> String {
  "assert-dyn-\{n}"
}
test "assert_ok_lazy" {
  let hits = [0]
  assert(true)
  assert(true, "unused")
  assert(true, bump_msg(hits))
  if hits[0] != 0 {
    panic("assert evaluated msg on true condition")
  }
}
test "assert_fail_default" {
  assert(false)
}
test "assert_fail_lit" {
  assert(false, "assert_lit_boom")
}
test "assert_fail_dyn" {
  assert(false, dyn_msg(7))
}
EOF

cat > "$TMP_DIR/assert_shadow_test.pion" <<'EOF'
fn assert(x : Int) -> Int {
  x + 10
}
test "assert_user_shadow" {
  if assert(5) != 15 {
    panic("user fn assert was hijacked")
  }
}
EOF

CAS_ASSERT="$TMP_DIR/cas_assert"
mkdir -p "$CAS_ASSERT"

for mode in --dev --release; do
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test "$mode" --filter assert_ok_lazy --json "$TMP_DIR/assert_test.pion" > "$TMP_DIR/assert_ok.json"
  python3 -S - "$TMP_DIR/assert_ok.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY

  set +e
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test "$mode" --filter assert_fail_default --json "$TMP_DIR/assert_test.pion" > "$TMP_DIR/assert_def.json"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "assert(false) must fail in $mode"
  grep -Fq "assertion failed" "$TMP_DIR/assert_def.json" || fail "missing default message in $mode: $(cat "$TMP_DIR/assert_def.json")"

  set +e
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test "$mode" --filter assert_fail_lit --json "$TMP_DIR/assert_test.pion" > "$TMP_DIR/assert_lit.json"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "assert(false, lit) must fail in $mode"
  grep -Fq "assert_lit_boom" "$TMP_DIR/assert_lit.json" || fail "missing lit message in $mode: $(cat "$TMP_DIR/assert_lit.json")"

  set +e
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test "$mode" --filter assert_fail_dyn --json "$TMP_DIR/assert_test.pion" > "$TMP_DIR/assert_dyn.json"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "assert(false, dyn) must fail in $mode"
  grep -Fq "assert-dyn-7" "$TMP_DIR/assert_dyn.json" || fail "missing dyn message in $mode: $(cat "$TMP_DIR/assert_dyn.json")"

  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test "$mode" --json "$TMP_DIR/assert_shadow_test.pion" > "$TMP_DIR/assert_shadow.json"
  python3 -S - "$TMP_DIR/assert_shadow.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY
done

if command -v node >/dev/null 2>&1; then
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test --release --target wasm32 --filter assert_ok_lazy --json "$TMP_DIR/assert_test.pion" > "$TMP_DIR/assert_wasm_ok.json"
  python3 -S - "$TMP_DIR/assert_wasm_ok.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY
  set +e
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test --release --target wasm32 --filter assert_fail_lit --json "$TMP_DIR/assert_test.pion" > "$TMP_DIR/assert_wasm_fail.json"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "wasm32 release assert(false, lit) must fail"
  python3 -S - "$TMP_DIR/assert_wasm_fail.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is False and d.get("failed") == 1, d
failed_names = [t.get("name") for t in d.get("tests", []) if not t.get("ok")]
assert failed_names == ["assert_fail_lit"], (failed_names, d)
PY
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test --release --target wasm32 --json "$TMP_DIR/assert_shadow_test.pion" > "$TMP_DIR/assert_wasm_shadow.json"
  python3 -S - "$TMP_DIR/assert_wasm_shadow.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["passed"] == 1 and d["failed"] == 0, d
PY

  cat > "$TMP_DIR/assert_trap.pion" <<'EOF'
pub extern "C" fn check_trap(flag : Int) -> Int = "check_trap" {
  assert(flag != 0, "trap-boom")
  42
}
EOF
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" build --release --target wasm32 --wasm-plugin --no-main --wasm-trap-panic -o "$TMP_DIR/assert_trap.wasm" "$TMP_DIR/assert_trap.pion"
  node -e '
const fs = require("node:fs");
const bytes = fs.readFileSync(process.argv[1]);
const mod = new WebAssembly.Module(bytes);
const imps = WebAssembly.Module.imports(mod).map((i) => i.module + "." + i.name);
if (imps.some((n) => n.includes("pion_panic"))) {
  console.error("unexpected pion_panic import:", imps);
  process.exit(1);
}
if (bytes.includes(Buffer.from("trap-boom"))) {
  console.error("dead trap-boom string survived --wasm-trap-panic");
  process.exit(1);
}
const inst = new WebAssembly.Instance(mod, {});
const okVal = inst.exports.check_trap(1);
if ((okVal | 0) !== 42) {
  console.error("expected check_trap(1) === 42, got:", okVal);
  process.exit(1);
}
let trapped = false;
try {
  inst.exports.check_trap(0);
} catch (e) {
  if (e instanceof WebAssembly.RuntimeError && /unreachable/i.test(String(e))) {
    trapped = true;
  } else {
    console.error("unexpected error on check_trap(0):", e);
    process.exit(1);
  }
}
if (!trapped) {
  console.error("check_trap(0) did not trap with unreachable");
  process.exit(1);
}
' "$TMP_DIR/assert_trap.wasm"
fi
assert_no_tmp_ssa "$CAS_ASSERT"

# R4 P1-1 & P1-2 runtime checks: same-filename lib.pion imported default arg
# must not drop caller assert(false) or hijack caller local closure `assert`.
mkdir -p "$TMP_DIR/r4_sdep" "$TMP_DIR/r4_c1" "$TMP_DIR/r4_c2"
cat > "$TMP_DIR/r4_sdep/pion.toml" <<'EOF'
[package]
name = "r4_sdep"
version = "0.1.0"
EOF
cat > "$TMP_DIR/r4_sdep/lib.pion" <<'EOF'
pub fn g(z : Bool = true, w : Bool = {
  let _ = 0
  let _ = 0
        assert(z, panic())
  z
}) -> Bool { w }
EOF
cat > "$TMP_DIR/r4_c1/pion.toml" <<'EOF'
[package]
name = "r4_c1"
version = "0.1.0"
[dependencies]
r4_sdep = { path = "../r4_sdep" }
EOF
cat > "$TMP_DIR/r4_c1/lib.pion" <<'EOF'
import "r4_sdep"
pub fn f() -> Unit {
  let _ = r4_sdep::g()
  assert(              false)
}
test "r4_c1_panics" {
  f()
}
EOF
cat > "$TMP_DIR/r4_c2/pion.toml" <<'EOF'
[package]
name = "r4_c2"
version = "0.1.0"
[dependencies]
r4_sdep = { path = "../r4_sdep" }
EOF
cat > "$TMP_DIR/r4_c2/lib.pion" <<'EOF'
import "r4_sdep"
pub fn f() -> Unit {
  let assert = fn(x : Bool) -> Unit { let _ = x }; let _ = r4_sdep::g()
        assert(false)
}
test "r4_c2_shadow_ok" {
  f()
}
EOF
for flag in "" "--release"; do
  set +e
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test $flag --json "$TMP_DIR/r4_c1" > "$TMP_DIR/r4_c1.json"
  rc1=$?
  set -e
  [ "$rc1" -ne 0 ] || fail "R4 P1-1 ($flag): caller assert(false) must panic"
  python3 -S - "$TMP_DIR/r4_c1.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is False and d.get("failed") == 1, d
PY
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test $flag --json "$TMP_DIR/r4_c2" > "$TMP_DIR/r4_c2.json"
  python3 -S - "$TMP_DIR/r4_c2.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is True and d.get("passed") == 1 and d.get("failed") == 0, d
PY
done
assert_no_tmp_ssa "$CAS_ASSERT"

# R5 P1-1 runtime check: check_binary_chain `panic() + panic()` at lib.pion:3:11
# in imported default arg must not overwrite caller `assert( false)` at lib.pion:3:11.
mkdir -p "$TMP_DIR/r5p1_sdep" "$TMP_DIR/r5p1_c"
cat > "$TMP_DIR/r5p1_sdep/pion.toml" <<'EOF'
[package]
name = "r5p1_sdep"
version = "0.1.0"
EOF
cat > "$TMP_DIR/r5p1_sdep/lib.pion" <<'EOF'
pub fn g(z : Bool = true, w : Bool = {
  assert(z,
  panic() + panic())
  z
}) -> Bool { w }
EOF
cat > "$TMP_DIR/r5p1_c/pion.toml" <<'EOF'
[package]
name = "r5p1_c"
version = "0.1.0"
[dependencies]
r5p1_sdep = { path = "../r5p1_sdep" }
EOF
cat > "$TMP_DIR/r5p1_c/lib.pion" <<'EOF'
import "r5p1_sdep"
pub fn f() -> Unit {
  assert( false); let _ = r5p1_sdep::g()
}
test "r5p1_c_panics" {
  f()
}
EOF
for flag in "" "--release"; do
  set +e
  PION_CACHE_DIR="$CAS_ASSERT" "$PIONC" test $flag --json "$TMP_DIR/r5p1_c" > "$TMP_DIR/r5p1_c.json"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "R5 P1-1 ($flag): caller assert( false) must panic"
  python3 -S - "$TMP_DIR/r5p1_c.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") is False and d.get("failed") == 1, d
PY
done
assert_no_tmp_ssa "$CAS_ASSERT"

echo "[PASS] E2E pionc test --release / --dev (help, mutex, debug_assert, assert, wasm32, testmeta isolation, build --release CAS sharing, -O3 c_sources, PION_J2_DISABLE parity, --isolate, multi-manifest, parallel==serial)"
