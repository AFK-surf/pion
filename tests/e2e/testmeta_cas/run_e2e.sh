#!/bin/sh
# End-to-end adversarial soundness tests for `pionc test --deps` source-hash
# `testmeta` + `testbin` CAS fast path and streaming SSA temp cleanup:
#   1. Hot rerun of `pionc test --deps` (including `--filter` switching & 0-test
#      package): `PION_CAS_TRACE=1` shows `testmeta` HIT, `bins built=0`, and
#      zero leftover `.ssa.tmp.*` files.
#   2. Soundness invalidation matrix (every single mutation MUST rebuild what
#      it affects and observe the new behavior):
#        (a) edit test source (`*_test.pion`) -> `testmeta` MISS
#        (b) edit tested package source (`lib.pion`) -> `testmeta` MISS
#        (c) edit upstream dependency implementation (`.o` changes, `.pionsig`
#            unchanged) -> importers' `testmeta` HIT, binaries relink by content
#        (d) edit upstream dependency public signature (`.pionsig` changes) -> MISS
#        (e) edit link `c_sources` / link flags -> every linking binary relinks
#        (f) delete `testbin/` file while keeping `testmeta/` intact -> MISS
#   1b. The same workspace copied to another absolute path -> every `testmeta`
#       HIT with the same results.
#   3. `pionc cache prune` and `pionc cache clear`/`clean` properly clean
#      `testmeta/`, and compile/type errors NEVER write `testmeta/`.
#
# Usage: sh tests/e2e/testmeta_cas/run_e2e.sh <pionc>
set -eu
# This suite counts links, test-binary runs, batches and CAS files: run every
# test (the `testres/` cache would serve unchanged pure passes without them).
export PION_NO_TEST_CACHE=1
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
BASE_TMP="$TMP_DIR"
trap 'rm -rf "$BASE_TMP"' EXIT

usable_cpus() {
  if [ "$(uname -s)" = Darwin ]; then
    _n=$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1)
  else
    _n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
  fi
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    _cg=$(awk 'NR==1 && $1 != "max" && $2 > 0 { q=int($1/$2); if (q<1) q=1; print q }' /sys/fs/cgroup/cpu.max 2>/dev/null || true)
    if [ -n "$_cg" ] && [ "$_cg" -lt "$_n" ] 2>/dev/null; then _n="$_cg"; fi
  fi
  case "$_n" in ""|*[!0-9]*) _n=1 ;; esac
  [ "$_n" -ge 1 ] || _n=1
  printf '%s\n' "$_n"
}

run_groups() {
  _rg_cpus=$(usable_cpus)
  _rg_rc=0
  if [ "$_rg_cpus" -lt 2 ]; then
    for _rg_fn in "$@"; do
      (
        TMP_DIR="$BASE_TMP/g_$_rg_fn"
        mkdir -p "$TMP_DIR/cas"
        e2e_seed_ccver "$TMP_DIR/cas"
        export PION_CACHE_DIR="$TMP_DIR/cas"
        "$_rg_fn"
      ) || _rg_rc=1
    done
    return "$_rg_rc"
  fi
  _rg_max=4
  [ "$_rg_cpus" -lt 4 ] && _rg_max=2
  _rg_pids=""
  _rg_n=0
  for _rg_fn in "$@"; do
    _rg_dir="$BASE_TMP/g_$_rg_fn"
    _rg_log="$BASE_TMP/g_$_rg_fn.log"
    mkdir -p "$_rg_dir/cas"
    e2e_seed_ccver "$_rg_dir/cas"
    (
      TMP_DIR="$_rg_dir"
      export PION_CACHE_DIR="$_rg_dir/cas"
      "$_rg_fn"
    ) > "$_rg_log" 2>&1 &
    _rg_pids="$_rg_pids $!"
    _rg_n=$((_rg_n + 1))
    if [ "$_rg_n" -ge "$_rg_max" ]; then
      for _rg_p in $_rg_pids; do
        wait "$_rg_p" || _rg_rc=1
      done
      _rg_pids=""
      _rg_n=0
    fi
  done
  for _rg_p in $_rg_pids; do
    wait "$_rg_p" || _rg_rc=1
  done
  for _rg_fn in "$@"; do
    cat "$BASE_TMP/g_$_rg_fn.log"
  done
  return "$_rg_rc"
}

fail() {
  echo "FAIL (testmeta_cas): $*" >&2
  exit 1
}

assert_no_tmp_ssa() {
  cas_d="$1"
  found="$(find "$cas_d/testbin" -name '*.ssa.tmp.*' 2>/dev/null || true)"
  if [ -n "$found" ]; then
    fail "leaked temp SSA files in $cas_d/testbin: $found"
  fi
}

echo "=== E2E: pionc test --deps testmeta CAS fast path & soundness ==="

# Sections 1-11 mutate a shared workspace. All later cases start fresh.
workspace_cases() {
WS="$TMP_DIR/ws"
mkdir -p "$WS/dep/src" "$WS/dep/csrc" "$WS/mid/src" "$WS/notests/src" "$WS/app/src"

wf > "$WS/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"

[link]
c_sources = ["csrc/dep_c.c"]
EOF
wf > "$WS/dep/csrc/dep_c.c" <<'EOF'
#include <stdint.h>
int64_t tm_dep_c_val(void) { return 10; }
EOF
wf > "$WS/dep/src/lib.pion" <<'EOF'
extern "C" fn tm_dep_c_val() -> Int64
pub fn dep_num() -> Int64 { unsafe { tm_dep_c_val() } + 1L }
EOF
wf > "$WS/dep/src/dep_test.pion" <<'EOF'
test "dep_basic" { debug_assert(dep_num() == 11L, "dep_basic") }
EOF

wf > "$WS/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
wf > "$WS/mid/src/lib.pion" <<'EOF'
import "dep"
pub fn mid_num() -> Int64 { dep::dep_num() * 2L }
EOF
wf > "$WS/mid/src/mid_test.pion" <<'EOF'
test "mid_alpha" { debug_assert(mid_num() == 22L, "mid_alpha") }
test "mid_beta" { debug_assert(mid_num() + 1L == 23L, "mid_beta") }
EOF

wf > "$WS/notests/pion.toml" <<'EOF'
[package]
name = "notests"
version = "0.1.0"
EOF
wf > "$WS/notests/src/lib.pion" <<'EOF'
pub fn helper() -> Int64 { 5L }
EOF

wf > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
notests = { path = "../notests" }
EOF
wf > "$WS/app/src/lib.pion" <<'EOF'
import "mid"
import "notests"
pub fn app_num() -> Int64 { mid::mid_num() + notests::helper() }
EOF
wf > "$WS/app/src/app_test.pion" <<'EOF'
test "app_alpha" { debug_assert(app_num() == 27L, "app_alpha") }
test "app_beta" { debug_assert(app_num() + 3L == 30L, "app_beta") }
EOF

CAS="$TMP_DIR/cas"
mkdir -p "$CAS"
e2e_seed_ccver "$CAS"

# ----------------------------------------------------------------------------
# 1. Cold run -> populates testmeta (incl. NONE for `notests`) + testbin, 0 tmp SSA
# ----------------------------------------------------------------------------
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/cold.json" 2> "$TMP_DIR/cold.trace"
assert_no_tmp_ssa "$CAS"
python3 -S - "$TMP_DIR/cold.json" "$TMP_DIR/cold.trace" "$CAS" <<'PYEOF'
import glob, json, os, sys
d = json.load(open(sys.argv[1]))
trace = open(sys.argv[2]).read()
cas = sys.argv[3]
assert d["ok"] is True and d["total"] == 5 and d["passed"] == 5 and d["failed"] == 0, d
assert "[cas] testmeta=app MISS" in trace, trace
assert "[cas] testmeta=notests MISS" in trace, trace
metas = glob.glob(os.path.join(cas, "testmeta", "*.tsv"))
assert len(metas) == 4, f"expected 4 testmeta files (dep, mid, notests, app), got {metas}"
has_none = any(open(m).read().splitlines()[0] == "testmeta-v2 NONE" for m in metas)
assert has_none, "expected NONE testmeta entry for 0-test package `notests`"
PYEOF

# 1b. The same workspace copied to another absolute path: every `testmeta`
#     HIT (the key holds no absolute directory) and the same results.
mkdir -p "$TMP_DIR/elsewhere/deeper"
cp -R "$WS" "$TMP_DIR/elsewhere/deeper/ws"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$TMP_DIR/elsewhere/deeper/ws/app" \
  > "$TMP_DIR/moved.json" 2> "$TMP_DIR/moved.trace"
python3 -S - "$TMP_DIR/cold.json" "$TMP_DIR/moved.json" "$TMP_DIR/moved.trace" <<'PYEOF'
import json, sys
a, b = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
trace = open(sys.argv[3]).read()
assert "testmeta=" in trace and "MISS" not in "".join(l for l in trace.splitlines() if "testmeta=" in l), trace
assert a == b, (a, b)
PYEOF
rm -rf "$TMP_DIR/elsewhere"
echo "(1b) workspace copied to another absolute path -> every testmeta HIT, same results -> OK"

# ----------------------------------------------------------------------------
# 2. Hot rerun + --filter switching (shared testmeta + testbin, 0 bins built)
# ----------------------------------------------------------------------------
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/hot.json" 2> "$TMP_DIR/hot.trace"
assert_no_tmp_ssa "$CAS"
python3 -S - "$TMP_DIR/hot.json" "$TMP_DIR/hot.trace" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
trace = open(sys.argv[2]).read()
assert d["ok"] is True and d["total"] == 5 and d["passed"] == 5 and d["failed"] == 0, d
for pkg in ("dep", "mid", "app"):
    assert f"[cas] testmeta={pkg} HIT okey=" in trace, trace
assert "[cas] testmeta=notests HIT none" in trace, trace
assert "[cas] testmeta=" in trace and "MISS" not in trace, trace
assert "[test] bins built=0" in trace, trace
PYEOF

# Filter switch: --filter alpha then --filter beta -> both 100% testmeta HIT!
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --filter alpha --json "$WS/app" \
  > "$TMP_DIR/flt_a.json" 2> "$TMP_DIR/flt_a.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --filter beta --json "$WS/app" \
  > "$TMP_DIR/flt_b.json" 2> "$TMP_DIR/flt_b.trace"
python3 -S - "$TMP_DIR/flt_a.json" "$TMP_DIR/flt_a.trace" "$TMP_DIR/flt_b.json" "$TMP_DIR/flt_b.trace" <<'PYEOF'
import json, sys
da, ta, db, tb = json.load(open(sys.argv[1])), open(sys.argv[2]).read(), json.load(open(sys.argv[3])), open(sys.argv[4]).read()
assert da["ok"] is True and da["total"] == 2 and da["passed"] == 2, da
assert db["ok"] is True and db["total"] == 2 and db["passed"] == 2, db
assert "MISS" not in ta and "[test] bins built=0" in ta, ta
assert "MISS" not in tb and "[test] bins built=0" in tb, tb
PYEOF
echo "(1-2) hot testmeta HIT + 0-test package + --filter sharing -> OK"

# ----------------------------------------------------------------------------
# 3. Soundness invalidation matrix
# ----------------------------------------------------------------------------
# (a) Edit test source (`app_test.pion`) -> must fail stale assertion
wf > "$WS/app/src/app_test.pion" <<'EOF'
test "app_alpha" { debug_assert(app_num() == 999L, "app_alpha_edited") }
test "app_beta" { debug_assert(app_num() + 3L == 30L, "app_beta") }
EOF
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/inv_a.json" 2> "$TMP_DIR/inv_a.trace"; then
  fail "(3a) expected failure after editing app_test.pion"
fi
python3 -S - "$TMP_DIR/inv_a.json" "$TMP_DIR/inv_a.trace" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
t = open(sys.argv[2]).read()
assert d["ok"] is False and d["failed"] == 1, d
assert "[cas] testmeta=app MISS" in t, t
assert "[cas] testmeta=dep HIT" in t and "[cas] testmeta=mid HIT" in t, t
PYEOF
# Restore app_test.pion
wf > "$WS/app/src/app_test.pion" <<'EOF'
test "app_alpha" { debug_assert(app_num() == 27L, "app_alpha") }
test "app_beta" { debug_assert(app_num() + 3L == 30L, "app_beta") }
EOF

# (b) Edit tested package source (`app/src/lib.pion`) -> must invalidate app
wf > "$WS/app/src/lib.pion" <<'EOF'
import "mid"
import "notests"
pub fn app_num() -> Int64 { mid::mid_num() + notests::helper() + 1L }
EOF
if PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" > "$TMP_DIR/inv_b.json"; then
  fail "(3b) expected failure after editing app/src/lib.pion"
fi
python3 -S - "$TMP_DIR/inv_b.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is False and d["failed"] == 2, d
PYEOF
wf > "$WS/app/src/lib.pion" <<'EOF'
import "mid"
import "notests"
pub fn app_num() -> Int64 { mid::mid_num() + notests::helper() }
EOF

# (c) Edit upstream dep implementation ONLY (`.o` changes, `.pionsig` UNCHANGED!)
wf > "$WS/dep/src/lib.pion" <<'EOF'
extern "C" fn tm_dep_c_val() -> Int64
pub fn dep_num() -> Int64 { unsafe { tm_dep_c_val() } + 2L }
EOF
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/inv_c.json" 2> "$TMP_DIR/inv_c.trace"; then
  fail "(3c) expected failure after editing upstream dep impl (same .pionsig)"
fi
python3 -S - "$TMP_DIR/inv_c.json" "$TMP_DIR/inv_c.trace" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
t = open(sys.argv[2]).read()
assert d["ok"] is False and d["failed"] == 5, d
# dep's own source changed; mid/app test sources and every upstream .pionsig/.pionstub
# are unchanged, so their testmeta (test list + test object) hits and only the
# binaries relink, keyed by the linked objects' content.
assert "[cas] testmeta=dep MISS" in t, t
assert "[cas] testmeta=mid HIT" in t and "[cas] testmeta=app HIT" in t, t
assert "[cas] test=mid MISS bin=" in t and "[cas] test=app MISS bin=" in t and "obj=HIT" in t, t
PYEOF
wf > "$WS/dep/src/lib.pion" <<'EOF'
extern "C" fn tm_dep_c_val() -> Int64
pub fn dep_num() -> Int64 { unsafe { tm_dep_c_val() } + 1L }
EOF

# (d) Edit upstream dep public signature (`.pionsig` changes) -> must invalidate downstream
wf > "$WS/dep/src/lib.pion" <<'EOF'
extern "C" fn tm_dep_c_val() -> Int64
pub fn dep_num() -> Int64 { unsafe { tm_dep_c_val() } + 1L }
pub fn dep_extra() -> Int64 { 7L }
EOF
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/inv_d.json" 2> "$TMP_DIR/inv_d.trace"
python3 -S - "$TMP_DIR/inv_d.json" "$TMP_DIR/inv_d.trace" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
t = open(sys.argv[2]).read()
assert d["ok"] is True and d["passed"] == 5, d
assert "[cas] testmeta=dep MISS" in t and "[cas] testmeta=mid MISS" in t and "[cas] testmeta=app MISS" in t, t
PYEOF

# (e) Edit `c_sources` -> must invalidate dep, mid, app
wf > "$WS/dep/csrc/dep_c.c" <<'EOF'
#include <stdint.h>
int64_t tm_dep_c_val(void) { return 20; }
EOF
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/inv_e.json" 2> "$TMP_DIR/inv_e.trace"; then
  fail "(3e) expected failure after editing c_sources"
fi
python3 -S - "$TMP_DIR/inv_e.json" "$TMP_DIR/inv_e.trace" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
t = open(sys.argv[2]).read()
assert d["ok"] is False and d["failed"] == 5, d
# A changed C object relinks every binary linking it (content-keyed `testbin`).
assert "[cas] test=dep MISS bin=" in t and "[cas] test=mid MISS bin=" in t and "[cas] test=app MISS bin=" in t, t
PYEOF
wf > "$WS/dep/csrc/dep_c.c" <<'EOF'
#include <stdint.h>
int64_t tm_dep_c_val(void) { return 10; }
EOF
PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" > /dev/null

# (f) Delete `testbin/` files while leaving `testmeta/` intact -> must cleanly MISS and rebuild
rm -rf "$CAS/testbin"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/inv_f.json" 2> "$TMP_DIR/inv_f.trace"
assert_no_tmp_ssa "$CAS"
python3 -S - "$TMP_DIR/inv_f.json" "$TMP_DIR/inv_f.trace" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
t = open(sys.argv[2]).read()
assert d["ok"] is True and d["passed"] == 5 and d["failed"] == 0, d
assert "[cas] testmeta=app MISS" in t and "[cas] testmeta=mid MISS" in t and "[cas] testmeta=dep MISS" in t, t
PYEOF
echo "(3a-3f) soundness invalidation matrix -> OK"

# ----------------------------------------------------------------------------
# 4. Compile/type error MUST NOT write testmeta, and no temp SSA leaked
# ----------------------------------------------------------------------------
CAS_ERR="$TMP_DIR/cas_err"
mkdir -p "$CAS_ERR"
e2e_seed_ccver "$CAS_ERR"
wf > "$WS/app/src/app_test.pion" <<'EOF'
test "app_bad_type" {
  let x : Int = "not_an_int"
  debug_assert(x == 0, "bad")
}
EOF
if PION_CACHE_DIR="$CAS_ERR" "$PIONC" test --deps --jobs 4 --json "$WS/app" > "$TMP_DIR/err.json" 2>&1; then
  fail "(4) expected type error in app_test.pion"
fi
assert_no_tmp_ssa "$CAS_ERR"
python3 -S - "$CAS_ERR" <<'PYEOF'
import glob, os, sys
cas = sys.argv[1]
metas = glob.glob(os.path.join(cas, "testmeta", "*.tsv"))
assert len(metas) == 0, f"compile error must not write testmeta, found: {metas}"
PYEOF
# Restore valid app_test.pion
wf > "$WS/app/src/app_test.pion" <<'EOF'
test "app_alpha" { debug_assert(app_num() == 27L, "app_alpha") }
test "app_beta" { debug_assert(app_num() + 3L == 30L, "app_beta") }
EOF
echo "(4) compile/type error writes 0 testmeta and leaks 0 temp SSA -> OK"

# ----------------------------------------------------------------------------
# 5. `cache stats`, `cache prune` (explicitly evicting `testmeta`), `cache clean`
# ----------------------------------------------------------------------------
STATS_BEFORE="$(PION_CACHE_DIR="$CAS" "$PIONC" cache stats --json)"
META_BEFORE="$(find "$CAS/testmeta" -name '*.tsv' 2>/dev/null | wc -l | tr -d ' ')"
[ "$META_BEFORE" -ge 4 ] || fail "(5) expected >= 4 testmeta files before prune, got $META_BEFORE"
PION_CACHE_DIR="$CAS" PION_CACHE_MAX_KB=1 "$PIONC" cache prune --json > "$TMP_DIR/prune.json"
python3 -S - "$STATS_BEFORE" "$TMP_DIR/prune.json" "$CAS" "$META_BEFORE" <<'PYEOF'
import glob, json, os, sys
sb = json.loads(sys.argv[1])
pr = json.load(open(sys.argv[2]))
cas = sys.argv[3]
meta_before = int(sys.argv[4])
assert sb["ok"] is True and sb["bin"]["files"] > 0, sb
assert pr["ok"] is True and pr["evicted"] > 0, pr
meta_after = len(glob.glob(os.path.join(cas, "testmeta", "*.tsv")))
assert meta_after < meta_before, f"expected cache prune to evict testmeta entries ({meta_before} -> {meta_after})"
PYEOF

PION_CACHE_DIR="$CAS" "$PIONC" clean --json > "$TMP_DIR/clean.json"
STATS_AFTER="$(PION_CACHE_DIR="$CAS" "$PIONC" cache stats --json)"
python3 -S - "$TMP_DIR/clean.json" "$STATS_AFTER" "$CAS" <<'PYEOF'
import glob, json, os, sys
cl = json.load(open(sys.argv[1]))
sa = json.loads(sys.argv[2])
cas = sys.argv[3]
assert cl["ok"] is True and cl["removed_files"] > 0, cl
assert sa["ok"] is True and sa["total_files"] == 0 and sa["total_bytes"] == 0, sa
metas = glob.glob(os.path.join(cas, "testmeta", "*.tsv"))
assert len(metas) == 0, f"expected 0 testmeta files after clean, got {metas}"
PYEOF
echo "(5) cache stats / prune (evicts testmeta) / clean -> OK"

# ----------------------------------------------------------------------------
# 6. Errors in the package itself MUST fail in both --jobs 1 and --jobs 4
#    and NEVER write `testmeta`
# ----------------------------------------------------------------------------
WS_V="$TMP_DIR/ws_verify"
mkdir -p "$WS_V/vdep/src" "$WS_V/vapp/src"
wf > "$WS_V/vdep/pion.toml" <<'EOF'
[package]
name = "vdep"
version = "0.1.0"
EOF
wf > "$WS_V/vdep/src/lib.pion" <<'EOF'
pub fn ok_val() -> Int { 1 }
EOF
wf > "$WS_V/vdep/src/vdep_test.pion" <<'EOF'
test "vdep_ok" { debug_assert(ok_val() == 1, "vdep_ok") }
EOF
wf > "$WS_V/vapp/pion.toml" <<'EOF'
[package]
name = "vapp"
version = "0.1.0"

[dependencies]
vdep = { path = "../vdep" }
EOF
wf > "$WS_V/vapp/src/lib.pion" <<'EOF'
import "vdep"
pub fn bad_float(x : Float) -> Float { x + "s" }
EOF
wf > "$WS_V/vapp/src/vapp_test.pion" <<'EOF'
test "vapp_bad" { debug_assert(bad_float(1.0) > 0.0, "vapp_bad") }
EOF
for J in 1 4; do
  CAS_V="$TMP_DIR/cas_verify_j${J}"
  mkdir -p "$CAS_V"
  e2e_seed_ccver "$CAS_V"
  if PION_CACHE_DIR="$CAS_V" "$PIONC" test --deps --jobs "$J" --json "$WS_V/vapp" > "$TMP_DIR/v_j${J}.json" 2>&1; then
    fail "(6) expected a type error to fail under --jobs $J"
  fi
  python3 -S - "$TMP_DIR/v_j${J}.json" "$CAS_V" <<'PYEOF'
import glob, json, os, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is False, d
metas = glob.glob(os.path.join(sys.argv[2], "testmeta", "*.tsv"))
assert len(metas) == 0, f"a failed check must not write testmeta: {metas}"
PYEOF
done
echo "(6) a type error fails under --jobs 1 & 4 with 0 testmeta -> OK"

# ----------------------------------------------------------------------------
# 7. Deterministic TOCTOU mid-run file edit via CC wrapper MUST NOT poison testmeta
# ----------------------------------------------------------------------------
CAS_TOCTOU="$TMP_DIR/cas_toctou"
mkdir -p "$CAS_TOCTOU"
e2e_seed_ccver "$CAS_TOCTOU"
REAL_CC="$(command -v "${CC:-cc}")"
MUTATE_FLAG="$TMP_DIR/toctou_mutated"
WRAP_CC="$TMP_DIR/wrap_cc.sh"
wf > "$WRAP_CC" <<EOF
#!/bin/sh
if [ ! -f "$MUTATE_FLAG" ]; then
  touch "$MUTATE_FLAG"
  cat > "$WS/app/src/lib.pion" <<'PIONEOF'
import "mid"
import "notests"
pub fn app_num() -> Int64 { 999L }
PIONEOF
fi
exec "$REAL_CC" "\$@"
EOF
chmod +x "$WRAP_CC"
# Cold run: `app/src/lib.pion` is snapshotted at workspace load BEFORE c_sources CC runs;
# mid-run disk edit during CC must NOT affect the compiled test binary or poison testmeta.
CC="$WRAP_CC" PION_CACHE_DIR="$CAS_TOCTOU" "$PIONC" test --deps --jobs 4 --json "$WS/app" > "$TMP_DIR/toctou1.json"
[ -f "$MUTATE_FLAG" ] || fail "(7) CC wrapper did not fire"
# Restore original app/src/lib.pion and run hot -> MUST hit testmeta and pass (not poisoned with 999L!)
wf > "$WS/app/src/lib.pion" <<'EOF'
import "mid"
import "notests"
pub fn app_num() -> Int64 { mid::mid_num() + notests::helper() }
EOF
CC="$WRAP_CC" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_TOCTOU" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/toctou2.json" 2> "$TMP_DIR/toctou2.trace"
python3 -S - "$TMP_DIR/toctou1.json" "$TMP_DIR/toctou2.json" "$TMP_DIR/toctou2.trace" <<'PYEOF'
import json, sys
d1, d2, tr = json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), open(sys.argv[3]).read()
assert d1["ok"] is True and d1["passed"] == 5 and d1["failed"] == 0, d1
assert d2["ok"] is True and d2["passed"] == 5 and d2["failed"] == 0, d2
assert "[cas] testmeta=app HIT okey=" in tr, tr
PYEOF
echo "(7) deterministic mid-run TOCTOU edit does not poison testmeta -> OK"

# ----------------------------------------------------------------------------
# 8. Corrupted `testmeta` files (garbage, ../escape, NONE + extra lines) safely MISS
# ----------------------------------------------------------------------------
python3 -S - "$CAS_TOCTOU" <<'PYEOF'
import glob, os, sys
metas = sorted(glob.glob(os.path.join(sys.argv[1], "testmeta", "*.tsv")))
assert len(metas) >= 3, metas
open(metas[0], "w").write("!!!garbage\\xbad\n")
open(metas[1], "w").write("testmeta-v2 ../escape\n1 src/lib.pion\nfake_test\n")
open(metas[2], "w").write("testmeta-v2 NONE\nextra_line\n")
PYEOF
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_TOCTOU" "$PIONC" test --deps --jobs 4 --json "$WS/app" \
  > "$TMP_DIR/corrupt.json" 2> "$TMP_DIR/corrupt.trace"
python3 -S - "$TMP_DIR/corrupt.json" "$TMP_DIR/corrupt.trace" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
tr = open(sys.argv[2]).read()
assert d["ok"] is True and d["passed"] == 5 and d["failed"] == 0, d
assert tr.count(" MISS key=") >= 3, tr
PYEOF
echo "(8) corrupted testmeta (garbage, ../escape, NONE+extra) safely misses and rebuilds -> OK"

# ----------------------------------------------------------------------------
# 9. Link failure (`-l nonexistent`) MUST NOT write `testmeta`
# ----------------------------------------------------------------------------
CAS_LERR="$TMP_DIR/cas_link_err"
mkdir -p "$CAS_LERR"
e2e_seed_ccver "$CAS_LERR"
if PION_CACHE_DIR="$CAS_LERR" "$PIONC" test --deps --jobs 4 -l nonexistent_pion_testmeta_lib_xyz --json "$WS/app" \
  > "$TMP_DIR/lerr.json" 2>&1; then
  fail "(9) expected link failure with nonexistent -l library"
fi
assert_no_tmp_ssa "$CAS_LERR"
python3 -S - "$CAS_LERR" <<'PYEOF'
import glob, os, sys
# Zero-test packages may have NONE meta, but tested packages that failed to link MUST NOT write testmeta.
metas = glob.glob(os.path.join(sys.argv[1], "testmeta", "*.tsv"))
non_none = [m for m in metas if open(m).read().splitlines()[0] != "testmeta-v2 NONE"]
assert len(non_none) == 0, f"link failure must not write non-NONE testmeta: {non_none}"
PYEOF
echo "(9) link failure writes 0 testbin testmeta and leaks 0 temp SSA -> OK"

# ----------------------------------------------------------------------------
# 10. Special characters in test names (tab, backslash, quote) round-trip + --filter
# ----------------------------------------------------------------------------
WS_SP="$TMP_DIR/ws_special"
mkdir -p "$WS_SP/sp/src"
wf > "$WS_SP/sp/pion.toml" <<'EOF'
[package]
name = "sp"
version = "0.1.0"
EOF
wf > "$WS_SP/sp/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
wf > "$WS_SP/sp/src/sp_test.pion" <<'EOF'
test "tab\tname\\slash\"quote" { debug_assert(one() == 1, "sp1") }
test "plain_other" { debug_assert(one() == 1, "sp2") }
EOF
CAS_SP="$TMP_DIR/cas_sp"
mkdir -p "$CAS_SP"
e2e_seed_ccver "$CAS_SP"
PION_CACHE_DIR="$CAS_SP" "$PIONC" test --deps --jobs 4 --json "$WS_SP/sp" > "$TMP_DIR/sp_cold.json"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_SP" "$PIONC" test --deps --jobs 4 --json "$WS_SP/sp" \
  > "$TMP_DIR/sp_hot.json" 2> "$TMP_DIR/sp_hot.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_SP" "$PIONC" test --deps --jobs 4 --filter 'slash"quote' --json "$WS_SP/sp" \
  > "$TMP_DIR/sp_flt.json" 2> "$TMP_DIR/sp_flt.trace"
python3 -S - "$TMP_DIR/sp_cold.json" "$TMP_DIR/sp_hot.json" "$TMP_DIR/sp_hot.trace" "$TMP_DIR/sp_flt.json" "$TMP_DIR/sp_flt.trace" <<'PYEOF'
import json, sys
c, h, ht, f, ft = open(sys.argv[1]).read(), open(sys.argv[2]).read(), open(sys.argv[3]).read(), json.load(open(sys.argv[4])), open(sys.argv[5]).read()
assert c == h, f"cold vs hot JSON mismatch:\n{c}\nvs\n{h}"
assert "[cas] testmeta=sp HIT okey=" in ht and "MISS" not in ht, ht
assert "[cas] testmeta=sp HIT okey=" in ft and "MISS" not in ft, ft
assert f["ok"] is True and f["total"] == 1 and f["passed"] == 1, f
assert f["tests"][0]["name"] == 'tab\tname\\slash"quote', f
PYEOF
echo "(10) special characters in test names round-trip through testmeta + --filter -> OK"

# ----------------------------------------------------------------------------
# 11. `--jobs 1` vs `--jobs 4` byte-identical JSON parity + `cli_libs` invalidation
# ----------------------------------------------------------------------------
CAS_P1="$TMP_DIR/cas_p1"
CAS_P4="$TMP_DIR/cas_p4"
mkdir -p "$CAS_P1" "$CAS_P4"
e2e_seed_ccver "$CAS_P1"
e2e_seed_ccver "$CAS_P4"
PION_CACHE_DIR="$CAS_P1" "$PIONC" test --deps --jobs 1 --json "$WS/app" > "$TMP_DIR/p1_cold.json"
PION_CACHE_DIR="$CAS_P1" "$PIONC" test --deps --jobs 1 --json "$WS/app" > "$TMP_DIR/p1_hot.json"
PION_CACHE_DIR="$CAS_P4" "$PIONC" test --deps --jobs 4 --json "$WS/app" > "$TMP_DIR/p4_cold.json"
PION_CACHE_DIR="$CAS_P4" "$PIONC" test --deps --jobs 4 --json "$WS/app" > "$TMP_DIR/p4_hot.json"
# Passing extra `-l m` changes cli_libs: only the link -> testmeta HITs, every
# binary relinks from its reused test object (the binary's key holds the link options)
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_P4" "$PIONC" test --deps --jobs 4 -l m --json "$WS/app" \
  > "$TMP_DIR/p4_lm.json" 2> "$TMP_DIR/p4_lm.trace"
python3 -S - "$TMP_DIR/p1_cold.json" "$TMP_DIR/p1_hot.json" "$TMP_DIR/p4_cold.json" "$TMP_DIR/p4_hot.json" "$TMP_DIR/p4_lm.json" "$TMP_DIR/p4_lm.trace" <<'PYEOF'
import json, sys
j1c, j1h, j4c, j4h = [open(sys.argv[i]).read() for i in range(1, 5)]
assert j1c == j1h == j4c == j4h, "jobs 1 vs 4 cold/hot JSON parity mismatch"
dlm = json.load(open(sys.argv[5]))
tlm = open(sys.argv[6]).read()
assert dlm["ok"] is True and dlm["passed"] == 5, dlm
assert "[cas] testmeta=app HIT okey=" in tlm and "testmeta=app MISS" not in tlm, tlm
assert "[cas] test=app MISS bin=" in tlm and "obj=HIT" in tlm, tlm
PYEOF
echo "(11) --jobs 1 vs --jobs 4 parity + cli_libs relink (testmeta HIT) -> OK"

}

zero_stub_cases() {
# ----------------------------------------------------------------------------
# 12. 0-byte `.pionstub` dependencies (empty `lib.pion` + small generic pkg)
#     under cold parallel `--jobs 4` (nmiss >= 2) vs `--jobs 1` JSON parity
# ----------------------------------------------------------------------------
WS_Z="$TMP_DIR/ws_zero_stub"
mkdir -p "$WS_Z/empty_dep/src" "$WS_Z/gen_dep/src" "$WS_Z/use_a/src" "$WS_Z/use_b/src" "$WS_Z/root/src"

wf > "$WS_Z/empty_dep/pion.toml" <<'EOF'
[package]
name = "empty_dep"
version = "0.1.0"
EOF
: > "$WS_Z/empty_dep/src/lib.pion"

wf > "$WS_Z/gen_dep/pion.toml" <<'EOF'
[package]
name = "gen_dep"
version = "0.1.0"
EOF
wf > "$WS_Z/gen_dep/src/lib.pion" <<'EOF'
pub fn id[T](x : T) -> T { x }
EOF

wf > "$WS_Z/use_a/pion.toml" <<'EOF'
[package]
name = "use_a"
version = "0.1.0"

[dependencies]
empty_dep = { path = "../empty_dep" }
gen_dep = { path = "../gen_dep" }
EOF
wf > "$WS_Z/use_a/src/lib.pion" <<'EOF'
import "empty_dep"
import "gen_dep"
pub fn a_val() -> Int { gen_dep::id(42) }
EOF
wf > "$WS_Z/use_a/src/use_a_test.pion" <<'EOF'
test "use_a_gen" { debug_assert(a_val() == 42, "use_a_gen") }
EOF

wf > "$WS_Z/use_b/pion.toml" <<'EOF'
[package]
name = "use_b"
version = "0.1.0"

[dependencies]
empty_dep = { path = "../empty_dep" }
gen_dep = { path = "../gen_dep" }
EOF
wf > "$WS_Z/use_b/src/lib.pion" <<'EOF'
import "empty_dep"
import "gen_dep"
pub fn b_val() -> String { gen_dep::id("ok") }
EOF
wf > "$WS_Z/use_b/src/use_b_test.pion" <<'EOF'
test "use_b_gen" { debug_assert(b_val() == "ok", "use_b_gen") }
EOF

wf > "$WS_Z/root/pion.toml" <<'EOF'
[package]
name = "root"
version = "0.1.0"

[dependencies]
use_a = { path = "../use_a" }
use_b = { path = "../use_b" }
EOF
wf > "$WS_Z/root/src/lib.pion" <<'EOF'
import "use_a"
import "use_b"
pub fn root_ok() -> Bool { use_a::a_val() == 42 && use_b::b_val() == "ok" }
EOF
wf > "$WS_Z/root/src/root_test.pion" <<'EOF'
test "root_both" { debug_assert(root_ok(), "root_both") }
EOF

CAS_Z1="$TMP_DIR/cas_z1"
CAS_Z4="$TMP_DIR/cas_z4"
mkdir -p "$CAS_Z1" "$CAS_Z4"
e2e_seed_ccver "$CAS_Z1"
e2e_seed_ccver "$CAS_Z4"
PION_CACHE_DIR="$CAS_Z1" "$PIONC" test --deps --jobs 1 --json "$WS_Z/root" > "$TMP_DIR/z_j1.json"
PION_CACHE_DIR="$CAS_Z4" "$PIONC" test --deps --jobs 4 --json "$WS_Z/root" > "$TMP_DIR/z_j4_cold.json"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_Z4" "$PIONC" test --deps --jobs 4 --json "$WS_Z/root" \
  > "$TMP_DIR/z_j4_hot.json" 2> "$TMP_DIR/z_j4_hot.trace"
python3 -S - "$TMP_DIR/z_j1.json" "$TMP_DIR/z_j4_cold.json" "$TMP_DIR/z_j4_hot.json" "$TMP_DIR/z_j4_hot.trace" "$CAS_Z4" <<'PYEOF'
import glob, json, os, sys
j1, j4c, j4h = open(sys.argv[1]).read(), open(sys.argv[2]).read(), open(sys.argv[3]).read()
tr = open(sys.argv[4]).read()
cas = sys.argv[5]
assert j1 == j4c == j4h, f"0-byte stub jobs 1 vs 4 mismatch:\n{j1}\n{j4c}\n{j4h}"
d = json.loads(j4c)
assert d["ok"] is True and d["total"] == 3 and d["passed"] == 3 and d["failed"] == 0, d
assert "MISS" not in tr and "[test] bins built=0" in tr, tr
# Confirm at least one 0-byte .pionstub actually existed in CAS_Z4
stubs = glob.glob(os.path.join(cas, "sig", "*.pionstub"))
zero_stubs = [s for s in stubs if os.path.getsize(s) == 0]
assert len(zero_stubs) >= 2, f"expected >=2 zero-byte .pionstub files, found {len(zero_stubs)} in {stubs}"
PYEOF
echo "(12) 0-byte .pionstub (empty lib + small generic pkg) cold --jobs 4 vs --jobs 1 parity -> OK"
}

dot_lib_cases() {

# 13. Versioned dotted `-l` stems (e.g. glib-2.0, pango-1.0, charset.1, c++.1) HIT testmeta/testbin,
#     while file extensions / colon-prefixed / response-file / traversal forms still BYPASS fail-closed (#538).
DOT_WS="$TMP_DIR/ws_dot_libs"
mkdir -p "$DOT_WS/ok_pkg/src" "$DOT_WS/ext_pkg/src" "$DOT_WS/sover_pkg/src" "$DOT_WS/colon_pkg/src" "$DOT_WS/trav_pkg/src" "$DOT_WS/lead_pkg/src" "$DOT_WS/rsp_pkg/src"
wf > "$DOT_WS/ok_pkg/pion.toml" <<'EOF'
[package]
name = "ok_pkg"
version = "0.1.0"

[link]
libs = ["glib-2.0", "pango-1.0", "charset.1", "c++.1"]
EOF
wf > "$DOT_WS/ok_pkg/src/lib.pion" <<'EOF'
pub fn v() -> Int { 7 }
EOF
wf > "$DOT_WS/ok_pkg/src/ok_test.pion" <<'EOF'
test "dot_ok" { debug_assert(v() == 7, "dot_ok") }
EOF

for bad_pair in "ext_pkg:foo.a" "sover_pkg:foo.so.2" "colon_pkg::libfoo.a" "trav_pkg:foo..bar" "lead_pkg:.foo" "rsp_pkg:@args.rsp"; do
  bname="${bad_pair%%:*}"
  blib="${bad_pair#*:}"
  wf > "$DOT_WS/$bname/pion.toml" <<EOF
[package]
name = "$bname"
version = "0.1.0"

[link]
libs = ["$blib"]
EOF
  printf 'pub fn v() -> Int { 7 }\n' > "$DOT_WS/$bname/src/lib.pion"
  printf 'test "t" { debug_assert(v() == 7, "t") }\n' > "$DOT_WS/$bname/src/t_test.pion"
done

# Thin CC wrapper that strips only the synthetic test `-l` args before invoking
# real CC. Plain sh: it runs for every compile and link of the 14 runs below, and
# a python3 start per call cost more than those small compiles themselves.
REAL_CC_DOT="$(command -v "${CC:-cc}")"
CC_DOT_WRAP="$TMP_DIR/cc_dot_wrap.sh"
wf > "$CC_DOT_WRAP" <<EOF
#!/bin/sh
for _a do
  shift
  case "\$_a" in
    '-lglib-2.0'|'-lpango-1.0'|'-lcharset.1'|'-lc++.1') continue ;;
    '-lfoo.a'|'-lfoo.so.2'|'-l:libfoo.a'|'-lfoo..bar'|'-l.foo'|'-l@args.rsp') continue ;;
    'glib-2.0.lib'|'pango-1.0.lib'|'charset.1.lib'|'c++.1.lib') continue ;;
    'foo.a.lib'|'foo.so.2.lib'|':libfoo.a.lib'|'foo..bar.lib'|'.foo.lib'|'@args.rsp.lib') continue ;;
  esac
  set -- "\$@" "\$_a"
done
exec "$REAL_CC_DOT" "\$@"
EOF
chmod +x "$CC_DOT_WRAP"

CAS_DOT="$TMP_DIR/cas_dot"
mkdir -p "$CAS_DOT"
e2e_seed_ccver "$CAS_DOT"
CC="$CC_DOT_WRAP" PION_CACHE_DIR="$CAS_DOT" "$PIONC" test --json "$DOT_WS/ok_pkg" > "$TMP_DIR/dot_ok1.json"
CC="$CC_DOT_WRAP" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_DOT" "$PIONC" test --json "$DOT_WS/ok_pkg" \
  > "$TMP_DIR/dot_ok2.json" 2> "$TMP_DIR/dot_ok2.trace"
for bname in ext_pkg sover_pkg colon_pkg trav_pkg lead_pkg rsp_pkg; do
  CC="$CC_DOT_WRAP" PION_CACHE_DIR="$CAS_DOT" "$PIONC" test --json "$DOT_WS/$bname" > "$TMP_DIR/dot_${bname}1.json"
  CC="$CC_DOT_WRAP" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_DOT" "$PIONC" test --json "$DOT_WS/$bname" \
    > "$TMP_DIR/dot_${bname}2.json" 2> "$TMP_DIR/dot_${bname}2.trace"
done
python3 -S - "$TMP_DIR" ext_pkg sover_pkg colon_pkg trav_pkg lead_pkg rsp_pkg <<'PYEOF'
import json, os, sys
td = sys.argv[1]
d = json.loads(open(os.path.join(td, "dot_ok2.json")).read())
tr = open(os.path.join(td, "dot_ok2.trace")).read()
assert d["ok"] is True and d["passed"] == 1, d
assert "[cas] testmeta=ok_pkg HIT okey=" in tr, tr
assert "[test] bins built=0" in tr, tr
for name in sys.argv[2:]:
    d = json.loads(open(os.path.join(td, f"dot_{name}2.json")).read())
    tr = open(os.path.join(td, f"dot_{name}2.trace")).read()
    assert d["ok"] is True and d["passed"] == 1, (name, d)
    # The test object never reads a link input: `testmeta` and the object HIT,
    # only the binary (unsafe `-l`) is relinked, never cached.
    assert f"[cas] testmeta={name} HIT okey=" in tr, f"expected testmeta HIT for {name}:\n{tr}"
    assert f"[cas] test={name} BYPASS bin=" in tr and " obj=HIT reason=lib" in tr, f"expected bin BYPASS obj=HIT reason=lib for {name}:\n{tr}"
    assert "[test] bins built=1" in tr, (name, tr)
PYEOF
echo "(13) versioned dotted -l stems HIT testmeta/testbin while file/colon/rsp/traversal forms HIT testmeta and relink (bin BYPASS) -> OK"
}

win_dot_cases() {
# 14. Windows targets (`amd64_win`) must NOT cache dotted or CWD-local `.lib` archives:
#     replacing `probe.1.lib` (or `probe_local.lib`) in CWD must produce updated output on warm build,
#     while a non-dotted system lib (`user32`, absent in CWD) still hits `nativebin` cache (proving
#     the cache path itself is active and cannot false-pass).
WIN_DOT_DIR="$TMP_DIR/win_dot_cwd"
mkdir -p "$WIN_DOT_DIR/tool" "$WIN_DOT_DIR/fix_dot/src" "$WIN_DOT_DIR/fix_local/src" "$WIN_DOT_DIR/fix_sys/src"
# Fake clang-cl linker that embeds the contents of any CWD `.lib` passed on argv into the output file
wf > "$WIN_DOT_DIR/tool/clang-cl" <<'EOF'
#!/bin/sh
exec python3 -S - "$@" <<'PYW'
import os, sys
out = None
libs = []
for a in sys.argv[1:]:
    if a == "--version":
        print("fake-clang-cl 1.0")
        sys.exit(0)
    if a.startswith("/Fe:"):
        out = a[4:]
    elif a.startswith("/Fe") and len(a) > 3:
        out = a[3:]
    elif a.endswith(".lib") and os.path.isfile(a):
        libs.append(a)
if not out:
    for i, a in enumerate(sys.argv[1:]):
        if a == "-o" and i + 1 < len(sys.argv[1:]):
            out = sys.argv[1:][i + 1]
if not out:
    sys.stderr.write("fake clang-cl: missing output path\n")
    sys.exit(1)
cnt_path = os.environ.get("FAKE_WIN_LINK_COUNT", "")
if cnt_path:
    n = int(open(cnt_path).read().strip()) + 1 if os.path.isfile(cnt_path) else 1
    open(cnt_path, "w").write(str(n))
payload = b"WIN_EXE:" + b"|".join(open(p, "rb").read() for p in libs)
open(out, "wb").write(payload)
os.chmod(out, 0o755)
PYW
EOF
chmod +x "$WIN_DOT_DIR/tool/clang-cl"
# Create a dummy amd64_win COFF archive so drv_rt_lib_detect_target recognizes PION_RT_LIB
python3 -S - "$WIN_DOT_DIR/rt_win.a" <<'PYW'
import struct, sys
# Minimal COFF x86_64 object (Machine=0x8664) inside a standard GNU ar archive
obj = struct.pack("<HHIIIHH", 0x8664, 0, 0, 0, 0, 0, 0)
hdr = b"rt.obj/".ljust(16, b" ") + b"0".ljust(12, b" ") + b"0".ljust(6, b" ") + b"0".ljust(6, b" ") + b"100644".ljust(8, b" ") + str(len(obj)).encode().ljust(10, b" ") + b"`\n"
open(sys.argv[1], "wb").write(b"!<arch>\n" + hdr + obj)
PYW

# Positive control: non-dotted Windows system lib (not in CWD) hits nativebin cache (links once across 2 builds)
wf > "$WIN_DOT_DIR/fix_sys/pion.toml" <<'EOF'
[package]
name = "fix_sys"
version = "0.1.0"

[link.windows]
libs = ["user32"]
EOF
printf 'fn main() -> Unit {}\n' > "$WIN_DOT_DIR/fix_sys/src/main.pion"
(
  cd "$WIN_DOT_DIR"
  env -u LIB -u LINK -u _LINK_ -u CL -u _CL_ -u LIBRARY_PATH \
    FAKE_WIN_LINK_COUNT="$WIN_DOT_DIR/sys_links.cnt" \
    CC="$WIN_DOT_DIR/tool/clang-cl" PION_RT_LIB="$WIN_DOT_DIR/rt_win.a" \
    PION_CACHE_DIR="$WIN_DOT_DIR/cas_fix_sys" \
    "$PIONC" build --release --target amd64_win "$WIN_DOT_DIR/fix_sys"
  env -u LIB -u LINK -u _LINK_ -u CL -u _CL_ -u LIBRARY_PATH \
    FAKE_WIN_LINK_COUNT="$WIN_DOT_DIR/sys_links.cnt" \
    CC="$WIN_DOT_DIR/tool/clang-cl" PION_RT_LIB="$WIN_DOT_DIR/rt_win.a" \
    PION_CACHE_DIR="$WIN_DOT_DIR/cas_fix_sys" \
    "$PIONC" build --release --target amd64_win "$WIN_DOT_DIR/fix_sys"
  [ "$(cat "$WIN_DOT_DIR/sys_links.cnt")" = "1" ] || { echo "FAIL: fix_sys expected 1 link (nativebin HIT), got $(cat "$WIN_DOT_DIR/sys_links.cnt")" >&2; exit 1; }
)

for wcase in "fix_dot:probe.1" "fix_local:probe_local"; do
  wdir="${wcase%%:*}"
  wlib="${wcase#*:}"
  wf > "$WIN_DOT_DIR/$wdir/pion.toml" <<EOF
[package]
name = "$wdir"
version = "0.1.0"

[link.windows]
libs = ["$wlib"]
EOF
  printf 'fn main() -> Unit {}\n' > "$WIN_DOT_DIR/$wdir/src/main.pion"
  (
    cd "$WIN_DOT_DIR"
    printf 'VAL=17\n' > "${wlib}.lib"
    env -u LIB -u LINK -u _LINK_ -u CL -u _CL_ -u LIBRARY_PATH \
      CC="$WIN_DOT_DIR/tool/clang-cl" PION_RT_LIB="$WIN_DOT_DIR/rt_win.a" \
      PION_CACHE_DIR="$WIN_DOT_DIR/cas_${wdir}" \
      "$PIONC" build --release --target amd64_win "$WIN_DOT_DIR/$wdir"
    cp "$WIN_DOT_DIR/cas_${wdir}/bin/"*.exe "$WIN_DOT_DIR/${wdir}_1.exe"
    printf 'VAL=43\n' > "${wlib}.lib"
    env -u LIB -u LINK -u _LINK_ -u CL -u _CL_ -u LIBRARY_PATH \
      CC="$WIN_DOT_DIR/tool/clang-cl" PION_RT_LIB="$WIN_DOT_DIR/rt_win.a" \
      PION_CACHE_DIR="$WIN_DOT_DIR/cas_${wdir}" \
      "$PIONC" build --release --target amd64_win "$WIN_DOT_DIR/$wdir"
    cp "$WIN_DOT_DIR/cas_${wdir}/bin/"*.exe "$WIN_DOT_DIR/${wdir}_2.exe"
    grep -q 'VAL=17' "$WIN_DOT_DIR/${wdir}_1.exe" || { echo "FAIL: $wdir initial exe missing VAL=17" >&2; exit 1; }
    grep -q 'VAL=43' "$WIN_DOT_DIR/${wdir}_2.exe" || { echo "FAIL: $wdir warm exe retained stale VAL=17 instead of VAL=43!" >&2; exit 1; }
  )
done
echo "(14) Windows amd64_win dotted & CWD-local .lib archives BYPASS bin cache on replacement -> OK"
}

embed_and_stub_cases() {

# (15) A test file's own compile-time data (`include_bytes` in `*_test.pion`):
# the `testmeta` HIT relinks the reused test object with the same data objects
# the cold run linked (`drv_test_job`), so the binary is the cold one.
EMB="$TMP_DIR/emb"
mkdir -p "$EMB/app/src" "$EMB/up/src"
printf '[workspace]\nmembers = ["app", "up"]\n' > "$EMB/pion.toml"
printf '[package]\nname = "up"\nversion = "0.1.0"\n' > "$EMB/up/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nup = { path = "../up" }\n' > "$EMB/app/pion.toml"
printf 'pub fn f() -> Int { 3 }\n' > "$EMB/up/src/lib.pion"
printf 'import "up"\npub fn n() -> Int { up::f() }\n' > "$EMB/app/src/lib.pion"
head -c 300000 /dev/zero > "$EMB/app/src/big"
printf 'let B : ImmBytes = include_bytes("big")\ntest "asset" { debug_assert(B.length() == 300000 && n() == 3, "asset") }\n' > "$EMB/app/src/asset_test.pion"
e1="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$EMB/cas" "$PIONC" test "$EMB/app" 2>&1)" || fail "(15) cold run: $e1"
e2="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$EMB/cas" "$PIONC" test "$EMB/app" 2>&1)" || fail "(15) testmeta HIT run: $e2"
printf '%s\n' "$e2" | grep -q '^\[cas\] testmeta=app HIT okey=' || fail "(15) second run must HIT testmeta: $e2"
b1="$(printf '%s\n' "$e1" | sed -n 's/^\[cas\] test=app MISS bin=\([0-9a-f]*\).*/\1/p')"
printf '%s\n' "$e2" | grep -q "^\\[cas\\] test=app HIT bin=$b1" || fail "(15) the HIT must reuse the cold binary ($b1): $e2"
echo "(15) include_bytes in a test file: testmeta HIT links the same data objects, same binary -> OK"

# (16) An upstream stub that does not load (the package declares its own `panic`,
# which the stub's folded `{ panic() }` bodies then name): the test object is
# built against the upstream's sources, so the importer's `testmeta` (keyed by
# the stub) is never written or reused, the run says so (`PION_CAS_TRACE=1`,
# `"stub_fallbacks"` in `--json`), and the tests still pass. Control: the same
# workspace without its own `panic` HITs `testmeta` on the second run. Two
# importers, so `--jobs 2` takes the parallel check+emit workers too.
FB="$TMP_DIR/stubfb"
mkdir -p "$FB/app/src" "$FB/app2/src" "$FB/up/src"
printf '[workspace]\nmembers = ["app", "app2", "up"]\n' > "$FB/pion.toml"
printf '[package]\nname = "up"\nversion = "0.1.0"\n' > "$FB/up/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nup = { path = "../up" }\n' > "$FB/app/pion.toml"
printf 'fn panic() -> Int { 5 }\npub fn name() -> String { "up" }\npub fn five() -> Int { panic() }\n' > "$FB/up/src/lib.pion"
printf 'import "up"\npub fn n() -> Int { up::five() + up::name().length() }\n' > "$FB/app/src/lib.pion"
printf 'test "n" { debug_assert(n() == 7, "n") }\n' > "$FB/app/src/n_test.pion"
printf '[package]\nname = "app2"\nversion = "0.1.0"\n\n[dependencies]\nup = { path = "../up" }\n' > "$FB/app2/pion.toml"
printf 'import "up"\npub fn m() -> Int { up::five() }\n' > "$FB/app2/src/lib.pion"
printf 'test "m" { debug_assert(m() == 5, "m") }\n' > "$FB/app2/src/m_test.pion"
# Run 1: `app` alone (serial path); run 2: the workspace, `--jobs 2` (parallel).
for run in 1 2; do
  if [ "$run" = 1 ]; then tgt="$FB/app"; want=1; else tgt="$FB"; want=2; fi
  PION_CAS_TRACE=1 PION_CACHE_DIR="$FB/cas" "$PIONC" test --json --jobs 2 "$tgt" > "$FB/fb$run.json" 2> "$FB/fb$run.trace" \
    || fail "(16) run $run with an unloadable upstream stub: $(cat "$FB/fb$run.json" "$FB/fb$run.trace")"
  grep -q '^\[cas\] testmeta=app NOCACHE stub-fallback=up ' "$FB/fb$run.trace" || fail "(16) run $run must say the stub fell back: $(cat "$FB/fb$run.trace")"
  if grep -q '^\[cas\] testmeta=app.* HIT' "$FB/fb$run.trace"; then fail "(16) run $run reused a testmeta: $(cat "$FB/fb$run.trace")"; fi
  python3 -S - "$FB/fb$run.json" "$want" <<'PYEOF' || fail "(16) run $run: json $(cat "$FB/fb$run.json")"
import json, sys
r = json.load(open(sys.argv[1]))
assert r["ok"] is True and r.get("stub_fallbacks") == int(sys.argv[2]), r
PYEOF
done
grep -q '^\[cas\] testmeta=app2 NOCACHE stub-fallback=up ' "$FB/fb2.trace" || fail "(16) parallel run must say app2's stub fell back: $(cat "$FB/fb2.trace")"
if [ -d "$FB/cas/testmeta" ]; then
  # Only `up` (no tests: a `NONE` entry, no upstream) may have one.
  for m in "$FB"/cas/testmeta/*.tsv; do
    [ -e "$m" ] || continue
    [ "$(head -n 1 "$m")" = "testmeta-v2 NONE" ] || fail "(16) an importer's testmeta was written: $m"
  done
fi
printf 'fn own_panic() -> Int { 5 }\npub fn name() -> String { "up" }\npub fn five() -> Int { own_panic() }\n' > "$FB/up/src/lib.pion"
for run in 3 4; do
  PION_CAS_TRACE=1 PION_CACHE_DIR="$FB/cas" "$PIONC" test --json --jobs 2 "$FB" > "$FB/fb$run.json" 2> "$FB/fb$run.trace" \
    || fail "(16) control run $run: $(cat "$FB/fb$run.json" "$FB/fb$run.trace")"
  if grep -q 'NOCACHE' "$FB/fb$run.trace" || grep -q stub_fallbacks "$FB/fb$run.json"; then fail "(16) control run $run fell back: $(cat "$FB/fb$run.trace")"; fi
done
grep -q '^\[cas\] testmeta=app HIT okey=' "$FB/fb4.trace" && grep -q '^\[cas\] testmeta=app2 HIT okey=' "$FB/fb4.trace" \
  || fail "(16) the control's second run must HIT both testmeta: $(cat "$FB/fb4.trace")"
echo "(16) unloadable upstream stub: tests pass, no testmeta written or reused, reported; control HITs -> OK"

# (17) A test object evicted alone (LRU), its binary and `testmeta` kept: the
# next run compiles the object again (and relinks), and the run after it HITs.
EV="$TMP_DIR/evict_obj"
mkdir -p "$EV/app/src" "$EV/up/src"
printf '[workspace]\nmembers = ["app", "up"]\n' > "$EV/pion.toml"
printf '[package]\nname = "up"\nversion = "0.1.0"\n' > "$EV/up/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nup = { path = "../up" }\n' > "$EV/app/pion.toml"
printf 'pub fn n() -> Int { 7 }\n' > "$EV/up/src/lib.pion"
printf 'import "up"\ntest "ok" { debug_assert(up::n() == 7, "n") }\n' > "$EV/app/src/n_test.pion"
PION_CACHE_DIR="$EV/cas" "$PIONC" test "$EV/app" > /dev/null 2>&1 || fail "(17) cold run"
for o in "$EV"/cas/testbin/*.o; do rm "$o"; done
PION_CAS_TRACE=1 PION_CACHE_DIR="$EV/cas" "$PIONC" test "$EV/app" > /dev/null 2> "$EV/r2.trace" || fail "(17) run 2: $(cat "$EV/r2.trace")"
grep -q '^\[cas\] test=app MISS bin=.* obj=MISS' "$EV/r2.trace" || fail "(17) run 2 must compile the object again: $(cat "$EV/r2.trace")"
[ "$(find "$EV/cas/testbin" -name '*.o' | wc -l)" -eq 1 ] || fail "(17) run 2 must leave the test object"
PION_CAS_TRACE=1 PION_CACHE_DIR="$EV/cas" "$PIONC" test "$EV/app" > /dev/null 2> "$EV/r3.trace" || fail "(17) run 3: $(cat "$EV/r3.trace")"
grep -q '^\[cas\] testmeta=app HIT okey=' "$EV/r3.trace" || fail "(17) run 3 must HIT testmeta: $(cat "$EV/r3.trace")"
echo "(17) test object evicted alone: compiled again once, then testmeta HIT -> OK"
}

none_fb_and_embed_none_cases() {

# (18) A package without tests over an upstream whose stub does not load gets
# no entry either (a `NONE` entry also says its test view checked clean, and
# that check read the upstream's sources): never cached, whichever way it is
# reached (tested itself, or with `--deps` from a tested importer).
NN="$TMP_DIR/none_fb"
mkdir -p "$NN/up/src" "$NN/mid/src" "$NN/app/src"
printf '[workspace]\nmembers = ["up", "mid", "app"]\n' > "$NN/pion.toml"
printf '[package]\nname = "up"\nversion = "0.1.0"\n' > "$NN/up/pion.toml"
printf '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nup = { path = "../up" }\n' > "$NN/mid/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nmid = { path = "../mid" }\n' > "$NN/app/pion.toml"
printf 'fn panic() -> Int { 5 }\npub fn five() -> Int { panic() }\npub fn name() -> String { "up" }\n' > "$NN/up/src/lib.pion"
printf 'import "up"\npub fn n() -> Int { up::five() + up::name().length() }\n' > "$NN/mid/src/lib.pion"
printf 'import "mid"\ntest "n" { debug_assert(mid::n() == 7, "n") }\n' > "$NN/app/src/x_test.pion"
PION_CAS_TRACE=1 PION_CACHE_DIR="$NN/cas" "$PIONC" test --json "$NN/mid" > "$NN/r1.json" 2> "$NN/r1.trace" || fail "(18) run 1: $(cat "$NN/r1.trace")"
PION_CAS_TRACE=1 PION_CACHE_DIR="$NN/cas" "$PIONC" test --json --deps "$NN/app" > "$NN/r2.json" 2> "$NN/r2.trace" || fail "(18) run 2: $(cat "$NN/r2.trace")"
PION_CAS_TRACE=1 PION_CACHE_DIR="$NN/cas" "$PIONC" test --json "$NN/mid" > "$NN/r3.json" 2> "$NN/r3.trace" || fail "(18) run 3: $(cat "$NN/r3.trace")"
for r in 1 2 3; do
  grep -q '^\[cas\] testmeta=mid NOCACHE stub-fallback=up ' "$NN/r$r.trace" || fail "(18) run $r: mid must not be cached: $(cat "$NN/r$r.trace")"
  if grep -q '^\[cas\] testmeta=mid HIT' "$NN/r$r.trace"; then fail "(18) run $r reused mid's entry: $(cat "$NN/r$r.trace")"; fi
done
grep -q '"stub_fallbacks":1' "$NN/r1.json" && grep -q '"stub_fallbacks":1' "$NN/r3.json" && grep -q '"stub_fallbacks":2' "$NN/r2.json" \
  || fail "(18) json: $(cat "$NN/r1.json" "$NN/r2.json" "$NN/r3.json")"
echo "(18) no-test package over an unloadable stub: never cached, reported every run -> OK"

# (19) An entry is keyed by what the package's compile-time builtins read
# (`K1`): a package without tests whose `include_bytes` reads a file HITs while
# the file is there; once the file is renamed or deleted (here an upstream's
# file, then its own), the next run fails like a cold one with
# `E_EMBED_NOT_FOUND`, never a HIT of the old entry.
EB="$TMP_DIR/embed_none"
mkdir -p "$EB/mid/vendor/up/src" "$EB/mid/src" "$EB/app/src"
printf '[workspace]\nmembers = ["mid/vendor/up", "mid", "app"]\n' > "$EB/pion.toml"
printf '[package]\nname = "up"\nversion = "0.1.0"\n' > "$EB/mid/vendor/up/pion.toml"
printf '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nup = { path = "vendor/up" }\n' > "$EB/mid/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nmid = { path = "../mid" }\n' > "$EB/app/pion.toml"
printf 'pub fn five() -> Int { 5 }\n' > "$EB/mid/vendor/up/src/lib.pion"
printf '// documentation\n' > "$EB/mid/vendor/up/src/note.pion"
printf 'own\n' > "$EB/mid/src/own.txt"
printf 'import "up"\nlet asset : ImmBytes = include_bytes("../vendor/up/src/note.pion")\nlet own : ImmBytes = include_bytes("own.txt")\npub fn n() -> Int { up::five() + asset.length() - 17 + own.length() - 4 }\n' > "$EB/mid/src/lib.pion"
printf 'import "mid"\ntest "n" { debug_assert(mid::n() == 5, "n") }\n' > "$EB/app/src/x_test.pion"
PION_CACHE_DIR="$EB/cas" "$PIONC" test --json --deps "$EB/app" > /dev/null 2>&1 || fail "(19) setup run"
PION_CAS_TRACE=1 PION_CACHE_DIR="$EB/cas" "$PIONC" test --json "$EB/mid" > /dev/null 2> "$EB/h.trace" || fail "(19) valid assets: $(cat "$EB/h.trace")"
PION_CAS_TRACE=1 PION_CACHE_DIR="$EB/cas" "$PIONC" test --json "$EB/mid" > /dev/null 2> "$EB/h2.trace" || fail "(19) valid assets, again: $(cat "$EB/h2.trace")"
grep -q '^\[cas\] testmeta=mid HIT none' "$EB/h2.trace" || fail "(19) valid assets must HIT: $(cat "$EB/h.trace" "$EB/h2.trace")"
embed_fails() { # <label>: warm and cold `test mid` both exit 1 with E_EMBED_NOT_FOUND
  for c in cas "cold_$1"; do
    set +e
    PION_CACHE_DIR="$EB/$c" "$PIONC" test --json "$EB/mid" > "$EB/$1.$c.json" 2>&1
    rc=$?
    set -e
    [ "$rc" -eq 1 ] && grep -q E_EMBED_NOT_FOUND "$EB/$1.$c.json" || fail "(19) $1 ($c): rc=$rc $(cat "$EB/$1.$c.json")"
  done
}
mv "$EB/mid/vendor/up/src/note.pion" "$EB/mid/vendor/up/src/renamed.pion"
embed_fails upstream_renamed
mv "$EB/mid/vendor/up/src/renamed.pion" "$EB/mid/vendor/up/src/note.pion"
rm "$EB/mid/src/own.txt"
embed_fails own_deleted
echo "(19) entries keyed by what builtins read: valid HIT, renamed upstream file / deleted own file fail warm and cold -> OK"
}

rtlink_and_extlink_and_prodchk_cases() {

# (20) The `testmeta` key hashes what the test object is compiled from, not the
# link: another runtime library (its content is in the test binary's key)
# HITs `testmeta` and only relinks the binary, with the test object reused.
RL="$TMP_DIR/rtlink"
mkdir -p "$RL/app/src" "$RL/up/src"
printf '[workspace]\nmembers = ["app", "up"]\n' > "$RL/pion.toml"
printf '[package]\nname = "up"\nversion = "0.1.0"\n' > "$RL/up/pion.toml"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nup = { path = "../up" }\n' > "$RL/app/pion.toml"
printf 'pub fn n() -> Int { 7 }\n' > "$RL/up/src/lib.pion"
printf 'import "up"\ntest "ok" { debug_assert(up::n() == 7, "n") }\n' > "$RL/app/src/n_test.pion"
RT_ORIG="${PION_RT_LIB:-$(dirname "$PIONC")/libpionrt.a}"
[ -f "$RT_ORIG" ] || fail "(20) no runtime library at $RT_ORIG"
cp "$RT_ORIG" "$RL/rt.a"
PION_RT_LIB="$RL/rt.a" PION_CACHE_DIR="$RL/cas" "$PIONC" test "$RL/app" > /dev/null 2>&1 || fail "(20) cold run"
printf 'int pion_e2e_extra_member_20(void) { return 20; }\n' > "$RL/extra.c"
${CC:-cc} -c -o "$RL/extra.o" "$RL/extra.c"
ar q "$RL/rt.a" "$RL/extra.o" 2>/dev/null
PION_RT_LIB="$RL/rt.a" PION_CAS_TRACE=1 PION_CACHE_DIR="$RL/cas" "$PIONC" test "$RL/app" > /dev/null 2> "$RL/r2.trace" || fail "(20) run with another runtime: $(cat "$RL/r2.trace")"
FP20_JSON="$(PION_RT_LIB="$RL/rt.a" PION_CACHE_DIR="$RL/cas" "$PIONC" doctor --json 2>/dev/null || true)"
if printf '%s\n' "$FP20_JSON" | grep -q '"cache_fp":{"mode":"semantic"'; then
  grep -q '^\[cas\] testmeta=app HIT okey=' "$RL/r2.trace" || fail "(20) another runtime must HIT testmeta in semantic fp mode: $(cat "$RL/r2.trace")"
  grep -q '^\[cas\] test=app MISS bin=.* obj=HIT' "$RL/r2.trace" || fail "(20) another runtime must relink from the reused test object in semantic fp mode: $(cat "$RL/r2.trace")"
  echo "(20) another runtime library (semantic fp): testmeta HIT, test object reused, binary relinked -> OK"
else
  grep -q '^\[cas\] testmeta=app MISS' "$RL/r2.trace" || fail "(20) another runtime must MISS testmeta in image fp fallback mode: $(cat "$RL/r2.trace")"
  grep -q '^\[cas\] test=app MISS bin=' "$RL/r2.trace" || fail "(20) another runtime must relink the test binary in image fp fallback mode: $(cat "$RL/r2.trace")"
  echo "(20) another runtime library (image fp fallback): testmeta MISS, binary relinked -> OK"
fi

# (22) A binary that may not be cached still reuses `testmeta` and the test
# object (neither reads a link input) and is relinked on every run, so a
# replaced external library or C stub is seen at once: a `LIBRARY_PATH` the
# key cannot prove (here a directory shadowing `libc`), `[link] search_paths`,
# `[link.test] c_sources` under that `LIBRARY_PATH`, and `--no-run` with it.
# A `LIBRARY_PATH` of plain static archives alone caches the binary too
# (`tests/e2e/libpath_bin_cache` covers that rule in full).
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  XL="$TMP_DIR/extlink"
  mkdir -p "$XL/lp/src" "$XL/sp/src" "$XL/sp/extlib" "$XL/cs/src" "$XL/libdir" "$XL/shadow" "$XL/cas"
  e2e_seed_ccver "$XL/cas"
  mk_lib22() { # <dir> <name> <fn> <value>
    printf '#include <stdint.h>\nint64_t %s(void) { return %s; }\n' "$3" "$4" > "$XL/$2.c"
    ${CC:-cc} -c -o "$XL/$2.o" "$XL/$2.c"
    rm -f "$1/lib$2.a"
    ar rcs "$1/lib$2.a" "$XL/$2.o"
  }
  printf '[package]\nname = "lp"\nversion = "0.1.0"\n\n[link]\nlibs = ["e155lp"]\n' > "$XL/lp/pion.toml"
  printf 'extern "C" fn e155_lp_val() -> Int64\npub fn v() -> Int64 { unsafe { e155_lp_val() } }\n' > "$XL/lp/src/lib.pion"
  printf 'test "lp_one" { debug_assert(v() == 1L, "lp_one") }\ntest "lp_two" { debug_assert(v() + 1L == 2L, "lp_two") }\n' > "$XL/lp/src/lp_test.pion"
  printf '[package]\nname = "sp"\nversion = "0.1.0"\n\n[link]\nlibs = ["e155sp"]\nsearch_paths = ["extlib"]\n' > "$XL/sp/pion.toml"
  printf 'extern "C" fn e155_sp_val() -> Int64\npub fn v() -> Int64 { unsafe { e155_sp_val() } }\n' > "$XL/sp/src/lib.pion"
  printf 'test "sp_one" { debug_assert(v() == 1L, "sp_one") }\n' > "$XL/sp/src/sp_test.pion"
  printf '[package]\nname = "cs"\nversion = "0.1.0"\n\n[link.test]\nc_sources = ["stub.c"]\n' > "$XL/cs/pion.toml"
  printf 'pub fn one() -> Int64 { 1L }\n' > "$XL/cs/src/lib.pion"
  printf 'extern "C" fn e155_cs_val() -> Int64\ntest "cs_one" { debug_assert(unsafe { e155_cs_val() } == one(), "cs_one") }\n' > "$XL/cs/src/cs_test.pion"
  printf '#include <stdint.h>\nint64_t e155_cs_val(void) { return 1; }\n' > "$XL/cs/stub.c"
  mk_lib22 "$XL/libdir" e155lp e155_lp_val 1
  mk_lib22 "$XL/sp/extlib" e155sp e155_sp_val 1
  # A `libc.a` the C driver could take for its own `-lc`: never cacheable.
  mk_lib22 "$XL/shadow" c e155_shadow_val 0
  LP22="$XL/libdir:$XL/shadow"
  # $1 label, $2 pkg, $3 expected failed count, $4 reason
  RUN22_SPECS=""
  run22() {
    _l="$1"; _p="$2"; _f="$3"; _r="$4"
    LIBRARY_PATH="$LP22" PION_CAS_TRACE=1 PION_CACHE_DIR="$XL/cas" "$PIONC" test --json "$XL/$_p" \
      > "$XL/$_l.json" 2> "$XL/$_l.trace" || true
    RUN22_SPECS="$RUN22_SPECS $_l:$_p:$_f:$_r"
  }
  for p22 in lp sp cs; do
    LIBRARY_PATH="$LP22" PION_CAS_TRACE=1 PION_CACHE_DIR="$XL/cas" "$PIONC" test --json "$XL/$p22" \
      > "$XL/${p22}_cold.json" 2> "$XL/${p22}_cold.trace" || fail "(22) cold $p22: $(cat "$XL/${p22}_cold.trace")"
    grep -q "^\[cas\] testmeta=$p22 MISS key=" "$XL/${p22}_cold.trace" || fail "(22) cold $p22 must MISS testmeta: $(cat "$XL/${p22}_cold.trace")"
  done
  [ "$(find "$XL/cas/testmeta" -name '*.tsv' | wc -l | tr -d ' ')" = 3 ] || fail "(22) cold runs must publish 3 testmeta entries"
  run22 lp_warm lp 0 LIBRARY_PATH
  run22 sp_warm sp 0 search_paths
  run22 cs_warm cs 0 LIBRARY_PATH
  # Replace the external inputs: the warm run links the new ones (never stale).
  mk_lib22 "$XL/libdir" e155lp e155_lp_val 2
  run22 lp_new lp 2 LIBRARY_PATH
  mk_lib22 "$XL/sp/extlib" e155sp e155_sp_val 2
  run22 sp_new sp 1 search_paths
  printf '#include <stdint.h>\nint64_t e155_cs_val(void) { return 2; }\n' > "$XL/cs/stub.c"
  run22 cs_new cs 1 LIBRARY_PATH
  python3 -S - "$XL" $RUN22_SPECS <<'PYEOF' || fail "(22) batched run22 checks failed"
import json, os, sys
xl = sys.argv[1]
for spec in sys.argv[2:]:
    label, name, nfail_s, reason = spec.split(":")
    nfail = int(nfail_s)
    d = json.load(open(os.path.join(xl, f"{label}.json")))
    tr = open(os.path.join(xl, f"{label}.trace")).read()
    assert d["failed"] == nfail and d["passed"] >= 1 - nfail, (label, d)
    assert f"[cas] testmeta={name} HIT okey=" in tr, (label, tr)
    line = [l for l in tr.splitlines() if l.startswith(f"[cas] test={name} ")]
    assert len(line) == 1 and " BYPASS bin=" in line[0] and line[0].endswith(f" obj=HIT reason={reason}"), (label, line)
    assert "[test] bins built=1" in tr, (label, tr)
PYEOF
  mk_lib22 "$XL/libdir" e155lp e155_lp_val 1
  # --no-run with LIBRARY_PATH: testmeta + object HIT, binary linked fresh,
  # twice in a row, and the returned binary runs.
  for r22 in 1 2; do
    LIBRARY_PATH="$LP22" PION_CAS_TRACE=1 PION_CACHE_DIR="$XL/cas" "$PIONC" test --no-run --json "$XL/lp" \
      > "$XL/nr$r22.json" 2> "$XL/nr$r22.trace" || fail "(22) --no-run $r22: $(cat "$XL/nr$r22.trace")"
    grep -q '^\[cas\] testmeta=lp HIT okey=' "$XL/nr$r22.trace" || fail "(22) --no-run $r22 must HIT testmeta: $(cat "$XL/nr$r22.trace")"
    grep -q '^\[cas\] test=lp BYPASS bin=.* obj=HIT reason=LIBRARY_PATH$' "$XL/nr$r22.trace" || fail "(22) --no-run $r22 must relink from the reused object: $(cat "$XL/nr$r22.trace")"
    nr_bin="$(python3 -S -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["ok"] and len(d["binaries"]) == 1, d; print(d["binaries"][0]["binary"])' "$XL/nr$r22.json")"
    "$nr_bin" 0 > /dev/null 2>&1 || fail "(22) --no-run $r22 binary failed"
  done
  # The same package with a `LIBRARY_PATH` of plain static archives only:
  # the binary is cached by the archive's content (MISS, then HIT), and a
  # replaced archive relinks it.
  run22c() { # <label> <expected test= state> <expected failed count>
    LIBRARY_PATH="$XL/libdir" PION_CAS_TRACE=1 PION_CACHE_DIR="$XL/cas" "$PIONC" test --json "$XL/lp" \
      > "$XL/$1.json" 2> "$XL/$1.trace" || true
    grep -q '^\[cas\] testmeta=lp HIT okey=' "$XL/$1.trace" || fail "(22) $1 must HIT testmeta: $(cat "$XL/$1.trace")"
    grep -q "^\[cas\] test=lp $2 " "$XL/$1.trace" || fail "(22) $1 must $2 testbin: $(cat "$XL/$1.trace")"
    grep -q "\"failed\":$3" "$XL/$1.json" || fail "(22) $1 expected $3 failed: $(cat "$XL/$1.json")"
  }
  run22c lpa_cold MISS 0
  run22c lpa_warm HIT 0
  mk_lib22 "$XL/libdir" e155lp e155_lp_val 2
  run22c lpa_new MISS 2
  run22c lpa_new_warm HIT 2
  echo "(22) uncached binaries (unprovable LIBRARY_PATH / search_paths / test c_sources / --no-run): testmeta + object HIT, relinked fresh; static-archive LIBRARY_PATH: testbin MISS then HIT -> OK"
fi

# (23) `pionc test --no-run` reuses `drv_bin_cache_eligible` (same gate as `pionc test` / `pionc build`):
#   - safe `libs = ["m"]` (and macOS `frameworks = ["Foundation"]`) and validated static `objects`:
#     MISS then HIT (0 relinks) both without `-o` and with `-o`; mutating `.a` invalidates (MISS);
#   - unsafe external inputs (`search_paths`, invalid `lib`, invalid `framework`, `-F` / `-Wl,-rpath`):
#     fail-closed BYPASS with exact `reason=<r>`;
#   - `out_inputs_incomplete` overwrite guard on `--no-run -o <existing|input>` remains intact.
if [ "$(uname -s)" = "Linux" ] || [ "$(uname -s)" = "Darwin" ]; then
  NR="$TMP_DIR/nr_bin_cache"
  mkdir -p "$NR/cas" "$NR/m_pkg/src" "$NR/obj_pkg/src" "$NR/sp_pkg/src" "$NR/sp_pkg/extlib" "$NR/badlib_pkg/src" "$NR/badflag_pkg/src"
  e2e_seed_ccver "$NR/cas"
  nr_mk_ar() { # <out_a> <val>
    printf '#include <stdint.h>\nint64_t nr23_val(void) { return %s; }\n' "$2" > "$NR/nr23.c"
    ${CC:-cc} -c -o "$NR/nr23.o" "$NR/nr23.c"
    rm -f "$1"
    ar rcs "$1" "$NR/nr23.o"
  }
  nr_bin_of() {
    python3 -S -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["ok"] and len(d["binaries"]) == 1, d; print(d["binaries"][0]["binary"])' "$1"
  }
  printf '[package]\nname = "nr_m"\nversion = "0.1.0"\n\n[link]\nlibs = ["m"]\n' > "$NR/m_pkg/pion.toml"
  printf 'pub fn v() -> Int64 { 1L }\n' > "$NR/m_pkg/src/lib.pion"
  printf 'test "ok" { debug_assert(v() == 1L, "ok") }\n' > "$NR/m_pkg/src/m_test.pion"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/m_pkg" > "$NR/m1.json" 2> "$NR/m1.trace" || fail "(23) m1: $(cat "$NR/m1.trace")"
  grep -q '^\[cas\] test=nr_m MISS bin=' "$NR/m1.trace" || fail "(23) m1 expected MISS: $(cat "$NR/m1.trace")"
  "$(nr_bin_of "$NR/m1.json")" 0 || fail "(23) m1 bin"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/m_pkg" > "$NR/m2.json" 2> "$NR/m2.trace" || fail "(23) m2: $(cat "$NR/m2.trace")"
  grep -q '^\[cas\] test=nr_m HIT bin=' "$NR/m2.trace" && grep -q '^\[test\] bins built=0 ' "$NR/m2.trace" || fail "(23) m2 expected HIT bins built=0: $(cat "$NR/m2.trace")"
  "$(nr_bin_of "$NR/m2.json")" 0 || fail "(23) m2 bin"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json -o "$NR/m_out" "$NR/m_pkg" > "$NR/m3.json" 2> "$NR/m3.trace" || fail "(23) m3: $(cat "$NR/m3.trace")"
  grep -q '^\[cas\] test=nr_m HIT bin=' "$NR/m3.trace" && grep -q '^\[test\] bins built=0 ' "$NR/m3.trace" || fail "(23) m3 expected HIT bins built=0: $(cat "$NR/m3.trace")"
  "$NR/m_out" 0 || fail "(23) m3 bin"
  # Overwrite guards remain intact for packages with `libs = ["m"]`.
  cp "$NR/m_pkg/src/lib.pion" "$NR/m_lib.orig"
  if PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json -o "$NR/m_pkg/src/lib.pion" "$NR/m_pkg" > "$NR/m_in.err" 2>&1; then
    fail "(23) --no-run -o unexpectedly overwrote input src/lib.pion"
  fi
  cmp -s "$NR/m_lib.orig" "$NR/m_pkg/src/lib.pion" || fail "(23) input src/lib.pion modified"
  printf 'keep-me\n' > "$NR/m_existing"
  if PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json -o "$NR/m_existing" "$NR/m_pkg" > "$NR/m_ex.err" 2>&1; then
    fail "(23) --no-run -o unexpectedly overwrote existing file with libs=['m']"
  fi
  [ "$(cat "$NR/m_existing")" = "keep-me" ] || fail "(23) existing file modified"

  # Safe static archive `objects`: MISS -> HIT (with and without -o), mutate .a -> MISS & new output.
  printf '[package]\nname = "nr_obj"\nversion = "0.1.0"\n\n[link]\nobjects = ["libnr23.a"]\n' > "$NR/obj_pkg/pion.toml"
  printf 'extern "C" fn nr23_val() -> Int64\npub fn v() -> Int64 { unsafe { nr23_val() } }\n' > "$NR/obj_pkg/src/lib.pion"
  printf 'test "seven" { debug_assert(v() == 7L, "seven") }\n' > "$NR/obj_pkg/src/o_test.pion"
  nr_mk_ar "$NR/obj_pkg/libnr23.a" 7
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/obj_pkg" > "$NR/o1.json" 2> "$NR/o1.trace" || fail "(23) o1: $(cat "$NR/o1.trace")"
  grep -q '^\[cas\] test=nr_obj MISS bin=' "$NR/o1.trace" || fail "(23) o1 expected MISS: $(cat "$NR/o1.trace")"
  "$(nr_bin_of "$NR/o1.json")" 0 || fail "(23) o1 bin"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/obj_pkg" > "$NR/o2.json" 2> "$NR/o2.trace" || fail "(23) o2: $(cat "$NR/o2.trace")"
  grep -q '^\[cas\] test=nr_obj HIT bin=' "$NR/o2.trace" && grep -q '^\[test\] bins built=0 ' "$NR/o2.trace" || fail "(23) o2 expected HIT: $(cat "$NR/o2.trace")"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json -o "$NR/o_out1" "$NR/obj_pkg" > "$NR/o3.json" 2> "$NR/o3.trace" || fail "(23) o3: $(cat "$NR/o3.trace")"
  grep -q '^\[cas\] test=nr_obj HIT bin=' "$NR/o3.trace" && grep -q '^\[test\] bins built=0 ' "$NR/o3.trace" || fail "(23) o3 expected HIT: $(cat "$NR/o3.trace")"
  "$NR/o_out1" 0 || fail "(23) o3 bin"
  nr_mk_ar "$NR/obj_pkg/libnr23.a" 8
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json -o "$NR/o_out2" "$NR/obj_pkg" > "$NR/o4.json" 2> "$NR/o4.trace" || fail "(23) o4: $(cat "$NR/o4.trace")"
  grep -q '^\[cas\] test=nr_obj MISS bin=.* obj=HIT$' "$NR/o4.trace" || fail "(23) o4 expected MISS obj=HIT after .a change: $(cat "$NR/o4.trace")"
  if "$NR/o_out2" 0 > /dev/null 2>&1; then fail "(23) o4 served stale binary after libnr23.a changed 7 -> 8"; fi

  # Unsafe `search_paths`, invalid `lib`, and unsafe `flags` MUST fail-closed BYPASS with exact reason.
  printf '[package]\nname = "nr_sp"\nversion = "0.1.0"\n\n[link]\nsearch_paths = ["extlib"]\n' > "$NR/sp_pkg/pion.toml"
  printf 'test "ok" { debug_assert(true, "ok") }\n' > "$NR/sp_pkg/src/t_test.pion"
  PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/sp_pkg" > /dev/null 2>&1 || fail "(23) sp1"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/sp_pkg" > /dev/null 2> "$NR/sp2.trace" || fail "(23) sp2"
  grep -q '^\[cas\] test=nr_sp BYPASS bin=.* obj=HIT reason=search_paths$' "$NR/sp2.trace" || fail "(23) sp2 expected reason=search_paths: $(cat "$NR/sp2.trace")"

  REAL_CC_NR="$(command -v "${CC:-cc}")"
  NR_STRIP_CC="$NR/strip_cc.sh"
  wf > "$NR_STRIP_CC" <<EOF
#!/bin/sh
_skip=0
for _a do
  shift
  if [ "\$_skip" = 1 ]; then _skip=0; continue; fi
  case "\$_a" in
    '-lfoo.a') continue ;;
    '-framework') _skip=1; continue ;;
  esac
  set -- "\$@" "\$_a"
done
exec "$REAL_CC_NR" "\$@"
EOF
  chmod +x "$NR_STRIP_CC"
  printf '[package]\nname = "nr_badlib"\nversion = "0.1.0"\n\n[link]\nlibs = ["foo.a"]\n' > "$NR/badlib_pkg/pion.toml"
  printf 'test "ok" { debug_assert(true, "ok") }\n' > "$NR/badlib_pkg/src/t_test.pion"
  CC="$NR_STRIP_CC" PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/badlib_pkg" > /dev/null 2>&1 || fail "(23) badlib1"
  CC="$NR_STRIP_CC" PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/badlib_pkg" > /dev/null 2> "$NR/badlib2.trace" || fail "(23) badlib2"
  grep -q '^\[cas\] test=nr_badlib BYPASS bin=.* obj=HIT reason=lib$' "$NR/badlib2.trace" || fail "(23) badlib2 expected reason=lib: $(cat "$NR/badlib2.trace")"

  if [ "$(uname -s)" = "Darwin" ]; then
    mkdir -p "$NR/fw_pkg/src" "$NR/badfw_pkg/src" "$NR/badfw_comma_pkg/src"
    printf '[package]\nname = "nr_fw"\nversion = "0.1.0"\n\n[link.macos]\nframeworks = ["Foundation"]\n' > "$NR/fw_pkg/pion.toml"
    printf 'test "ok" { debug_assert(true, "ok") }\n' > "$NR/fw_pkg/src/t_test.pion"
    PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/fw_pkg" > "$NR/fw1.json" 2> "$NR/fw1.trace" || fail "(23) fw1: $(cat "$NR/fw1.trace")"
    grep -q '^\[cas\] test=nr_fw MISS bin=' "$NR/fw1.trace" || fail "(23) fw1 expected MISS: $(cat "$NR/fw1.trace")"
    PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/fw_pkg" > "$NR/fw2.json" 2> "$NR/fw2.trace" || fail "(23) fw2: $(cat "$NR/fw2.trace")"
    grep -q '^\[cas\] test=nr_fw HIT bin=' "$NR/fw2.trace" && grep -q '^\[test\] bins built=0 ' "$NR/fw2.trace" || fail "(23) fw2 expected HIT: $(cat "$NR/fw2.trace")"
    PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json -o "$NR/fw_out" "$NR/fw_pkg" > "$NR/fw3.json" 2> "$NR/fw3.trace" || fail "(23) fw3: $(cat "$NR/fw3.trace")"
    grep -q '^\[cas\] test=nr_fw HIT bin=' "$NR/fw3.trace" && grep -q '^\[test\] bins built=0 ' "$NR/fw3.trace" || fail "(23) fw3 expected HIT: $(cat "$NR/fw3.trace")"
    "$NR/fw_out" 0 || fail "(23) fw3 bin"

    for bf_pair in "badfw_pkg:../Evil" "badfw_comma_pkg:Foundation,suffix"; do
      bf_dir="${bf_pair%%:*}"
      bf_name="${bf_pair#*:}"
      printf '[package]\nname = "nr_%s"\nversion = "0.1.0"\n\n[link.macos]\nframeworks = ["%s"]\n' "$bf_dir" "$bf_name" > "$NR/$bf_dir/pion.toml"
      printf 'test "ok" { debug_assert(true, "ok") }\n' > "$NR/$bf_dir/src/t_test.pion"
      CC="$NR_STRIP_CC" PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/$bf_dir" > /dev/null 2>&1 || fail "(23) $bf_dir 1"
      CC="$NR_STRIP_CC" PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/$bf_dir" > /dev/null 2> "$NR/${bf_dir}.trace" || fail "(23) $bf_dir 2"
      grep -q "^\[cas\] test=nr_${bf_dir} BYPASS bin=.* obj=HIT reason=framework$" "$NR/${bf_dir}.trace" || fail "(23) $bf_dir expected reason=framework: $(cat "$NR/${bf_dir}.trace")"
    done

    printf '[package]\nname = "nr_badflag"\nversion = "0.1.0"\n\n[link.macos]\nflags = ["-F/nonexistent_pion_fw_dir"]\n' > "$NR/badflag_pkg/pion.toml"
  else
    printf '[package]\nname = "nr_badflag"\nversion = "0.1.0"\n\n[link]\nflags = ["-Wl,-rpath,/nonexistent_pion_dir"]\n' > "$NR/badflag_pkg/pion.toml"
  fi
  printf 'test "ok" { debug_assert(true, "ok") }\n' > "$NR/badflag_pkg/src/t_test.pion"
  PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/badflag_pkg" > /dev/null 2>&1 || fail "(23) badflag1"
  PION_CAS_TRACE=1 PION_CACHE_DIR="$NR/cas" "$PIONC" test --no-run --json "$NR/badflag_pkg" > /dev/null 2> "$NR/badflag2.trace" || fail "(23) badflag2"
  grep -q '^\[cas\] test=nr_badflag BYPASS bin=.* obj=HIT reason=flag$' "$NR/badflag2.trace" || fail "(23) badflag2 expected reason=flag: $(cat "$NR/badflag2.trace")"
  echo "(23) --no-run bin cache reuse (libs=['m'], macOS frameworks=['Foundation'], static objects MISS->HIT->MISS) + fail-closed BYPASS (search_paths/lib/framework/flag) + overwrite guard -> OK"
fi

# (24) Grouped test package with [dev-dependencies] + build_define + include_str:
#   a) Cold run -DFLAG=a writes PRODCHK OK (K_A).
#   b) Editing only *_test.pion hits PRODCHK OK (0 prod recheck).
#   c) Editing one prod function body takes prodchk-rec-v1 incremental pkg_check_on (checked < total).
#   d) Switching -DFLAG=a -> -DFLAG=b changes pchk_key and never hits stale PRODCHK OK.
#   e) include_str("missing.txt") and deleted data.txt return E_EMBED_NOT_FOUND and write 0 new PRODCHK OK.
#   f) Editing a prod file after warm PRODCHK OK to import [dev-dependencies] fails and writes 0 new PRODCHK OK.
#   g) After a prod build writes prod_chunk_fp .rec, editing a prod body still checks incrementally via drv_check_prod_sources_inc, and dev-dep misuse still fails.
PE="$TMP_DIR/prodchk_embed"
mkdir -p "$PE/devdep/src" "$PE/pkg/src" "$PE/app/src"
wf > "$PE/devdep/pion.toml" <<'EOF'
[package]
name = "pe_devdep"
version = "0.1.0"
EOF
wf > "$PE/devdep/src/lib.pion" <<'EOF'
pub fn dev_only_secret() -> Int { 99 }
EOF
wf > "$PE/pkg/pion.toml" <<'EOF'
[package]
name = "pe_pkg"
version = "0.1.0"

[dev-dependencies]
pe_devdep = { path = "../devdep" }
EOF
wf > "$PE/app/pion.toml" <<'EOF'
[package]
name = "pe_app"
version = "0.1.0"

[dependencies]
pe_pkg = { path = "../pkg" }
EOF
printf 'hello' > "$PE/pkg/src/data.txt"
wf > "$PE/pkg/src/embed.pion" <<'EOF'
let flag_val : Option[String] = build_define("FLAG")
let data_txt : String = include_str("data.txt")
pub fn embed_flag() -> Option[String] { flag_val }
pub fn embed_data() -> String { data_txt }
EOF
python3 -S - "$PE/pkg/src" <<'PY'
import os, sys
src = sys.argv[1]
for i in range(20):
    with open(os.path.join(src, f"p{i:02d}.pion"), "w", encoding="utf-8") as f:
        f.write(f"pub fn pf_{i:02d}(x : Int) -> Int {{ x + {i} }}\n")
PY
wf > "$PE/pkg/src/lib.pion" <<'EOF'
pub fn pe_sum(x : Int) -> Int {
  pf_00(x) + pf_01(x) + pf_02(x) + pf_03(x) + embed_data().length()
}
EOF
wf > "$PE/app/src/main.pion" <<'EOF'
import "pe_pkg"
fn main() -> Unit {
  if pe_pkg::pe_sum(1) <= 0 { panic("bad") }
}
EOF
write_pe_test() {
  _expect="$1"
  _note="$2"
  wf > "$PE/pkg/src/t_test.pion" <<EOF
import "pe_devdep"
test "pe_check" {
  // $_note
  debug_assert(pe_devdep::dev_only_secret() == 99, "devdep")
  debug_assert(embed_data() == "hello", "data")
  match embed_flag() {
    Some(v) => debug_assert(v == "$_expect", "flag")
    None => debug_assert(false, "missing flag")
  }
  debug_assert(pe_sum(1) > 0, "sum")
}
EOF
}
list_prodchk_keys() {
  python3 -S - "$1" <<'PY'
import os, sys
d = os.path.join(sys.argv[1], "testmeta")
out = []
if os.path.isdir(d):
    for name in sorted(os.listdir(d)):
        if name.endswith(".tsv"):
            p = os.path.join(d, name)
            try:
                if open(p, "r", encoding="utf-8").read() == "PRODCHK OK\n":
                    out.append(name[:-4])
            except OSError:
                pass
print("\n".join(out))
PY
}
PE_CAS="$PE/cas"
write_pe_test "a" "cold"
PION_CAS_TRACE=1 PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=a --jobs 4 --json "$PE/pkg" > "$PE/a0.json" 2> "$PE/a0.trace" || fail "(24a) cold -DFLAG=a failed: $(cat "$PE/a0.json" "$PE/a0.trace")"
grep -q '"passed":1' "$PE/a0.json" && grep -q '"failed":0' "$PE/a0.json" || fail "(24a) expected 1 pass: $(cat "$PE/a0.json")"
PE_KEYS_A0="$(list_prodchk_keys "$PE_CAS")"
[ "$(printf '%s\n' "$PE_KEYS_A0" | grep -c .)" -eq 1 ] || fail "(24a) expected 1 PRODCHK OK file, got: $PE_KEYS_A0"
PE_KA="$PE_KEYS_A0"
PE_KA16="$(printf '%.16s' "$PE_KA")"

# (24b) Test-only edit hits PRODCHK OK (0 prod recheck)
write_pe_test "a" "test_only_edit"
PION_CAS_TRACE=1 PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=a --jobs 4 --json "$PE/pkg" > "$PE/b.json" 2> "$PE/b.trace" || fail "(24b) test-only edit failed: $(cat "$PE/b.json" "$PE/b.trace")"
grep -q "^\[cas\] test-prodchk=pe_pkg HIT key=$PE_KA16$" "$PE/b.trace" || fail "(24b) expected PRODCHK HIT key=$PE_KA16: $(cat "$PE/b.trace")"
[ "$(grep -c '^\[cas\] checked=pe_pkg files=' "$PE/b.trace" || true)" -le 1 ] || fail "(24b) unexpected prod recheck on test-only edit: $(cat "$PE/b.trace")"

# (24c) Prod body edit takes prodchk-rec-v1 incremental pkg_check_on (checked < total)
wf > "$PE/pkg/src/p00.pion" <<'EOF'
pub fn pf_00(x : Int) -> Int { x + 10 - 10 }
EOF
PION_CAS_TRACE=1 PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=a --jobs 4 --json "$PE/pkg" > "$PE/c.json" 2> "$PE/c.trace" || fail "(24c) prod body edit failed: $(cat "$PE/c.json" "$PE/c.trace")"
if grep -q '^\[cas\] test-prodchk=pe_pkg HIT' "$PE/c.trace"; then fail "(24c) must miss PRODCHK on prod edit: $(cat "$PE/c.trace")"; fi
python3 -S - "$PE/c.trace" <<'PY' || fail "(24c) expected incremental prodchk-rec-v1 pkg_check_on"
import re, sys
tr = open(sys.argv[1], "r", encoding="utf-8").read()
hits = re.findall(r'^\[cas\] checked=pe_pkg files=(\d+)/(\d+)$', tr, re.M)
prod = [(int(a), int(b)) for a, b in hits if int(b) == 22]
assert prod, f"expected prod check trace (*/22), got {hits}\n{tr}"
assert all(a < b for a, b in prod), f"expected incremental checked < total, got {prod}\n{tr}"
PY
PE_KEYS_A1="$(list_prodchk_keys "$PE_CAS")"
[ "$(printf '%s\n' "$PE_KEYS_A1" | grep -c .)" -eq 2 ] || fail "(24c) expected 2 PRODCHK OK files, got: $PE_KEYS_A1"

# (24d) Switching -DFLAG=a -> -DFLAG=b changes pchk_key and never hits stale PRODCHK OK
write_pe_test "b" "flag_b"
PION_CAS_TRACE=1 PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=b --jobs 4 --json "$PE/pkg" > "$PE/d.json" 2> "$PE/d.trace" || fail "(24d) -DFLAG=b failed: $(cat "$PE/d.json" "$PE/d.trace")"
if grep -q '^\[cas\] test-prodchk=pe_pkg HIT' "$PE/d.trace"; then fail "(24d) must not hit stale PRODCHK across -DFLAG change: $(cat "$PE/d.trace")"; fi
PE_KEYS_B="$(list_prodchk_keys "$PE_CAS")"
[ "$(printf '%s\n' "$PE_KEYS_B" | grep -c .)" -eq 3 ] || fail "(24d) expected 3 distinct PRODCHK OK files, got: $PE_KEYS_B"
PE_KB="$(printf '%s\n' "$PE_KEYS_B" | grep -vxF "$PE_KEYS_A1" | head -n 1)"
PE_KB16="$(printf '%.16s' "$PE_KB")"
write_pe_test "b" "flag_b_warm"
PION_CAS_TRACE=1 PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=b --jobs 4 --json "$PE/pkg" > "$PE/d2.json" 2> "$PE/d2.trace" || fail "(24d) warm -DFLAG=b failed: $(cat "$PE/d2.json" "$PE/d2.trace")"
grep -q "^\[cas\] test-prodchk=pe_pkg HIT key=$PE_KB16$" "$PE/d2.trace" || fail "(24d) expected PRODCHK HIT key=$PE_KB16: $(cat "$PE/d2.trace")"

# (24e) include_str("missing.txt") and deleted data.txt fail and write 0 new PRODCHK OK
cp "$PE/pkg/src/p01.pion" "$PE/p01.pion.orig"
printf 'let bad_missing : String = include_str("missing.txt")\n' >> "$PE/pkg/src/p01.pion"
set +e
PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=b --jobs 4 --json "$PE/pkg" > "$PE/e1.json" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] && grep -q 'E_EMBED_NOT_FOUND' "$PE/e1.json" || fail "(24e1) expected E_EMBED_NOT_FOUND (rc=$rc): $(cat "$PE/e1.json")"
[ "$(list_prodchk_keys "$PE_CAS")" = "$PE_KEYS_B" ] || fail "(24e1) missing.txt wrote PRODCHK OK"
mv "$PE/p01.pion.orig" "$PE/pkg/src/p01.pion"

rm "$PE/pkg/src/data.txt"
set +e
PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=b --jobs 4 --json "$PE/pkg" > "$PE/e2.json" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] && grep -q 'E_EMBED_NOT_FOUND' "$PE/e2.json" || fail "(24e2) expected E_EMBED_NOT_FOUND on deleted data.txt (rc=$rc): $(cat "$PE/e2.json")"
[ "$(list_prodchk_keys "$PE_CAS")" = "$PE_KEYS_B" ] || fail "(24e2) deleted data.txt wrote PRODCHK OK"
printf 'hello' > "$PE/pkg/src/data.txt"

# (24f) Warm PRODCHK OK -> prod illegally references [dev-dependencies] -> must fail and write 0 new PRODCHK OK
cp "$PE/pkg/src/p02.pion" "$PE/p02.pion.orig"
wf > "$PE/pkg/src/p02.pion" <<'EOF'
import "pe_devdep"
pub fn pf_02(x : Int) -> Int { x + 2 + pe_devdep::dev_only_secret() }
EOF
set +e
PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=b --jobs 4 --json "$PE/pkg" > "$PE/f.json" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "(24f) prod referencing [dev-dependencies] must fail: $(cat "$PE/f.json")"
[ "$(list_prodchk_keys "$PE_CAS")" = "$PE_KEYS_B" ] || fail "(24f) dev-dep violation wrote PRODCHK OK"
mv "$PE/p02.pion.orig" "$PE/pkg/src/p02.pion"

# (24g) prod_chunk_fp .rec exists (from prod build) -> prod body edit still checks incrementally via drv_check_prod_sources_inc
PION_CACHE_DIR="$PE_CAS" "$PIONC" build -DFLAG=a -o "$PE/pe_app_bin" "$PE/app" > /dev/null 2>&1 || fail "(24g) prod build failed"
write_pe_test "a" "after_prod_build"
wf > "$PE/pkg/src/p03.pion" <<'EOF'
pub fn pf_03(x : Int) -> Int { x + 13 - 10 }
EOF
PION_CAS_TRACE=1 PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=a --jobs 4 --json "$PE/pkg" > "$PE/g.json" 2> "$PE/g.trace" || fail "(24g) incremental after prod build failed: $(cat "$PE/g.json" "$PE/g.trace")"
python3 -S - "$PE/g.trace" <<'PY' || fail "(24g) expected incremental drv_check_prod_sources_inc"
import re, sys
tr = open(sys.argv[1], "r", encoding="utf-8").read()
hits = re.findall(r'^\[cas\] checked=pe_pkg files=(\d+)/(\d+)$', tr, re.M)
prod = [(int(a), int(b)) for a, b in hits if int(b) == 22]
assert prod and all(a < b for a, b in prod), f"expected incremental prod check (*/22), got {hits}\n{tr}"
PY
PE_KEYS_G="$(list_prodchk_keys "$PE_CAS")"
cp "$PE/pkg/src/p04.pion" "$PE/p04.pion.orig"
wf > "$PE/pkg/src/p04.pion" <<'EOF'
import "pe_devdep"
pub fn pf_04(x : Int) -> Int { x + 4 + pe_devdep::dev_only_secret() }
EOF
set +e
PION_CACHE_DIR="$PE_CAS" "$PIONC" test -DFLAG=a --jobs 4 --json "$PE/pkg" > "$PE/g2.json" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "(24g2) prod referencing [dev-dependencies] after prod build must fail: $(cat "$PE/g2.json")"
[ "$(list_prodchk_keys "$PE_CAS")" = "$PE_KEYS_G" ] || fail "(24g2) dev-dep violation after prod build wrote PRODCHK OK"
mv "$PE/p04.pion.orig" "$PE/pkg/src/p04.pion"
echo "(24) grouped dev-dep pkg with build_define + include_str: PRODCHK HIT, incremental prodchk-rec-v1 & prod_reuse, -DFLAG isolation, missing/deleted embed & dev-dep rejection -> OK"

}

# Section 21 (one large package, the longest section) runs after sections
# 1-11 so that the two halves of e2e_pair take about the same time.
chunk_cases() {
# (21) Large test package (>= drv_chunk_min_bytes SSA) multi-core QBE chunking
# and `objs-v2` cache reuse:
#   a) Cold run with `--jobs 1` produces `obj/<okey>.objs` + chunk `.o`/`.cmeta`
#      (no monolith `testbin/<okey>.o`, no leaked `*.ssa.tmp.*`).
#   b) Switching `--filter` AND `--jobs 4` hits `testmeta` + `testbin`
#      (`bins built=0`, 0 QBE) — proving both filter reuse and `--jobs 1`<->`4` parity.
#   c) Deleting `testbin/<bkey>` hits `objs-v2` and only relinks (`obj=HIT`, 0 QBE).
#   d) Editing 1 test function recompiles only affected chunks (`hit > 0`, `miss < total`).
#   e) Deleting AND corrupting a single chunk `.o` cleanly rebuilds the bad chunk and passes.
#   e2) Flipping one byte of a chunk `.o` (same length) rebuilds only that chunk.
#   f) Private / bad `pins` path writes 0 files to shared `obj/`, `testbin/`, `testmeta/`.
#   g) Large `pionc bench` (>= drv_chunk_min_bytes SSA) compiles via private chunks and passes.
#   h) A cold `PION_NO_DIRECT_OBJ=1` run chunks through the assembler path.
#   i) `cache pack-ci --drop-testbin` keeps `testmeta/`: the next run hits it and
#      the chunks in `obj/` (0 QBE, only relinks); a test added afterwards
#      misses the kept entry (never a stale test list) and runs.
QC="$TMP_DIR/qbe_chunks"
mkdir -p "$QC/pkg/src"
cat > "$QC/pkg/pion.toml" <<'EOF'
[package]
name = "bigtest"
version = "0.1.0"
EOF
gen_big_test_pkg() {
  _out_lib="$1"
  _out_test="$2"
  _tval="$3"
  python3 -S - "$_out_lib" "$_out_test" "$_tval" <<'PY'
import sys
lib_p, test_p, tval = sys.argv[1], sys.argv[2], int(sys.argv[3])
n_fns = 2400
lines = []
for i in range(n_fns):
    vis = "pub " if i % 2 == 0 else ""
    lines.append(f'{vis}fn helper_{i}(x : Int) -> Int {{')
    lines.append(f'  let s = "bigtest_fn_{i}_" + x.to_string()')
    lines.append(f'  let mut acc = x + {i * 7 + 3}')
    lines.append('  let mut k = 0')
    lines.append('  while k < 4 {')
    lines.append('    acc = (acc * 31 + s.length() + k) % 1000003')
    lines.append(f'    if acc % 7 == 3 {{ acc = acc + "pad_{i}".length() }}')
    lines.append('    k = k + 1')
    lines.append('  }')
    lines.append('  acc')
    lines.append('}')
lines.append("pub fn sum_helpers(x : Int) -> Int {")
lines.append("  let mut s = helper_0(x) & 255")
lines.append("  if x < 0 {")
for i in range(1, n_fns):
    lines.append(f"    s = s + (helper_{i}(x) & 255)")
lines.append("  }")
lines.append("  s + 1")
lines.append("}")
lines.append('bench "chunk_bench" {')
lines.append('  let v = sum_helpers(3)')
lines.append('  debug_assert(v > 0, "bench")')
lines.append('}')
with open(lib_p, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
tlines = [
    'test "chunk_alpha" {',
    '  let v = sum_helpers(7)',
    '  debug_assert(v > 0, "alpha")',
    '}',
    'test "chunk_beta" {',
    f'  let expected = {tval}',
    '  let v = sum_helpers(7)',
    '  debug_assert(v > 0 && expected > 0, "beta")',
    '}',
]
with open(test_p, "w", encoding="utf-8") as f:
    f.write("\n".join(tlines) + "\n")
PY
}
gen_big_test_pkg "$QC/pkg/src/lib.pion" "$QC/pkg/src/big_test.pion" 101

# 21a: Cold run with --jobs 1 produces objs-v2 manifest + chunk .o/.cmeta, no testbin/<okey>.o
QCAS="$QC/cas"
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 1 --filter "chunk_alpha" "$QC/pkg" > "$QC/a.out" 2> "$QC/a.trace" || fail "(21a) cold --jobs 1 chunked test failed: $(cat "$QC/a.trace")"
grep -q '^\[cas\] test=bigtest chunks=' "$QC/a.trace" || fail "(21a) expected chunked QBE trace: $(cat "$QC/a.trace")"
assert_no_tmp_ssa "$QCAS"
python3 -S - "$QCAS" "$QC/a.trace" <<'PY'
import glob, os, re, sys
cas, tr_p = sys.argv[1], sys.argv[2]
tr = open(tr_p, "r", encoding="utf-8").read()
m = re.search(r'^\[cas\] test=bigtest chunks=(\d+) hit=(\d+) miss=(\d+) okey=([0-9a-f]+)', tr, re.M)
assert m, f"missing chunks trace: {tr}"
n_tot, n_hit, n_miss = int(m.group(1)), int(m.group(2)), int(m.group(3))
assert n_tot >= 2 and n_hit == 0 and n_miss == n_tot, f"cold expected all miss, got {m.group(0)}"
mans = glob.glob(os.path.join(cas, "obj", "*.objs"))
assert len(mans) == 1, f"expected 1 objs-v2 manifest in obj/, got {mans}"
lines = open(mans[0], "r", encoding="utf-8").read().splitlines()
assert lines[0].startswith("objs-v2\t"), f"bad header: {lines[0]}"
ckeys = [ln.split("\t")[0] for ln in lines[1:] if ln]
assert len(ckeys) == n_tot, f"manifest chunk count {len(ckeys)} != {n_tot}"
for ck in ckeys:
    assert os.path.isfile(os.path.join(cas, "obj", ck + ".o")), f"missing chunk .o: {ck}"
    assert os.path.isfile(os.path.join(cas, "obj", ck + ".cmeta")), f"missing chunk .cmeta: {ck}"
tb_objs = glob.glob(os.path.join(cas, "testbin", "*.o"))
assert len(tb_objs) == 0, f"expected no monolith testbin/*.o for chunked pkg, got {tb_objs}"
tmps = glob.glob(os.path.join(cas, "ssa_tmp", "**", "*.ssa*"), recursive=True)
assert len(tmps) == 0, f"leaked temp ssa files: {tmps}"
PY

# 21b: Switch --filter AND --jobs 4 -> hits --jobs 1 testmeta + testbin (0 QBE, bins built=0)
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 4 --filter "chunk_beta" "$QC/pkg" > "$QC/b.out" 2> "$QC/b.trace" || fail "(21b) filter+--jobs 4 switch failed: $(cat "$QC/b.trace")"
grep -q '^\[cas\] testmeta=bigtest HIT okey=' "$QC/b.trace" || fail "(21b) expected testmeta HIT: $(cat "$QC/b.trace")"
grep -q '^\[cas\] test=bigtest HIT bin=' "$QC/b.trace" || fail "(21b) expected testbin HIT: $(cat "$QC/b.trace")"
grep -q '^\[test\] bins built=0 ' "$QC/b.trace" || fail "(21b) expected bins built=0: $(cat "$QC/b.trace")"

# 21c: Delete testbin/<bkey> -> hits objs-v2 manifest and only relinks (obj=HIT, 0 QBE)
find "$QCAS/testbin" -maxdepth 1 -type f ! -name '*.reach' -exec rm -f {} +
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 4 --filter "chunk_alpha" "$QC/pkg" > "$QC/c.out" 2> "$QC/c.trace" || fail "(21c) relink from objs-v2 failed: $(cat "$QC/c.trace")"
grep -q '^\[cas\] testmeta=bigtest HIT okey=' "$QC/c.trace" || fail "(21c) expected testmeta HIT: $(cat "$QC/c.trace")"
grep -q '^\[cas\] test=bigtest MISS bin=.* obj=HIT' "$QC/c.trace" || fail "(21c) expected obj=HIT relink: $(cat "$QC/c.trace")"
if grep -q '^\[cas\] test=bigtest chunks=' "$QC/c.trace"; then
  fail "(21c) must not run QBE when objs-v2 hits: $(cat "$QC/c.trace")"
fi

# 21d: Edit 1 test function -> incremental chunk hits > 0
cat > "$QC/pkg/src/big_test.pion" <<'PION'
test "chunk_alpha" {
  let v = sum_helpers(7)
  debug_assert(v > 0, "alpha")
}
test "chunk_beta" {
  let expected = 202
  let v = sum_helpers(7)
  debug_assert(v > 0 && expected > 0, "beta")
}
PION
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 4 --filter "chunk_beta" "$QC/pkg" > "$QC/d.out" 2> "$QC/d.trace" || fail "(21d) incremental chunked test failed: $(cat "$QC/d.trace")"
python3 -S - "$QC/d.trace" <<'PY'
import re, sys
tr = open(sys.argv[1], "r", encoding="utf-8").read()
m = re.search(r'^\[cas\] test=bigtest chunks=(\d+) hit=(\d+) miss=(\d+)', tr, re.M)
assert m, f"missing chunks trace on edit: {tr}"
n_tot, n_hit, n_miss = int(m.group(1)), int(m.group(2)), int(m.group(3))
assert n_tot >= 2 and n_hit >= 1 and n_miss < n_tot, f"expected partial chunk reuse, got {m.group(0)}"
PY

# 21e: Delete one chunk .o AND corrupt another chunk .o -> cleanly self-heals & passes
python3 -S - "$QCAS" <<'PY'
import glob, os, sys
cas = sys.argv[1]
mans = sorted(glob.glob(os.path.join(cas, "obj", "*.objs")), key=os.path.getmtime)
lines = open(mans[-1], "r", encoding="utf-8").read().splitlines()
ckeys = [ln.split("\t")[0] for ln in lines[1:] if ln]
assert len(ckeys) >= 2
os.remove(os.path.join(cas, "obj", ckeys[0] + ".o"))
# Corrupt second chunk (truncate to 12 bytes)
with open(os.path.join(cas, "obj", ckeys[1] + ".o"), "wb") as f:
    f.write(b"corrupt_1234")
PY
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 4 --filter "chunk_alpha" "$QC/pkg" > "$QC/e.out" 2> "$QC/e.trace" || fail "(21e) self-heal after deleted+corrupt chunks failed: $(cat "$QC/e.trace")"
grep -q '^\[cas\] test=bigtest chunks=' "$QC/e.trace" || fail "(21e) expected chunk rebuild after corruption: $(cat "$QC/e.trace")"

# 21e2: Flip one byte of one chunk .o (same length, only its SHA-256 changes)
# -> the testmeta probe misses and only that chunk is recompiled (bad_chunks).
python3 -S - "$QCAS" "$QC/e.trace" <<'PY'
import glob, os, re, sys
cas, tr_p = sys.argv[1], sys.argv[2]
m = re.search(r'^\[cas\] test=bigtest chunks=\d+ hit=\d+ miss=\d+ okey=([0-9a-f]+)', open(tr_p, encoding="utf-8").read(), re.M)
mans = [p for p in glob.glob(os.path.join(cas, "obj", "*.objs")) if os.path.basename(p).startswith(m.group(1))]
assert len(mans) == 1, f"expected one manifest for okey {m.group(1)}: {mans}"
ckeys = [ln.split("\t")[0] for ln in open(mans[0], encoding="utf-8").read().splitlines()[1:] if ln]
assert len(ckeys) >= 2
obj = os.path.join(cas, "obj", ckeys[-1] + ".o")
data = bytearray(open(obj, "rb").read())
data[len(data) // 2] ^= 0xFF
tmp = obj + ".flip"
with open(tmp, "wb") as f:
    f.write(data)
os.replace(tmp, obj)
PY
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 4 --filter "chunk_alpha" "$QC/pkg" > "$QC/e2.out" 2> "$QC/e2.trace" || fail "(21e2) bit-flipped chunk run failed: $(cat "$QC/e2.trace")"
if grep -q '^\[cas\] testmeta=bigtest HIT' "$QC/e2.trace"; then
  fail "(21e2) testmeta must miss on a bit-flipped chunk: $(cat "$QC/e2.trace")"
fi
python3 -S - "$QC/e2.trace" <<'PY'
import re, sys
tr = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^\[cas\] test=bigtest chunks=(\d+) hit=(\d+) miss=(\d+)', tr, re.M)
assert m, f"missing chunks trace after bit flip: {tr}"
n_tot, n_hit, n_miss = int(m.group(1)), int(m.group(2)), int(m.group(3))
assert n_tot >= 2 and n_miss == 1 and n_hit == n_tot - 1, f"expected exactly the flipped chunk rebuilt, got {m.group(0)}"
PY
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 4 --filter "chunk_alpha" "$QC/pkg" > "$QC/e3.out" 2> "$QC/e3.trace" || fail "(21e2) rerun after repair failed: $(cat "$QC/e3.trace")"
grep -q '^\[cas\] testmeta=bigtest HIT okey=' "$QC/e3.trace" || fail "(21e2) expected testmeta HIT after repair: $(cat "$QC/e3.trace")"

# 21i: pack-ci --drop-testbin keeps testmeta/: the next run skips checking and
# emitting the package (testmeta HIT, chunks HIT, 0 QBE) and only relinks.
PCI="$(PION_CACHE_DIR="$QCAS" "$PIONC" cache pack-ci --json --cache-dir "$QCAS" --git-dir "$QC/nogit" --drop-testbin)" || fail "(21i) pack-ci --drop-testbin: $PCI"
printf '%s' "$PCI" | python3 -S -c 'import json, sys; d = json.loads(sys.stdin.read().splitlines()[-1]); sys.exit(0 if "testbin" in d["removed_dirs"] and "testmeta" not in d["removed_dirs"] else "removed_dirs %s" % d["removed_dirs"])' || fail "(21i) pack-ci report: $PCI"
[ ! -e "$QCAS/testbin" ] || fail "(21i) --drop-testbin left testbin/"
ls "$QCAS"/testmeta/*.tsv > /dev/null 2>&1 || fail "(21i) --drop-testbin removed testmeta/"
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 4 --json "$QC/pkg" > "$QC/i.out" 2> "$QC/i.trace" || fail "(21i) run after --drop-testbin failed: $(cat "$QC/i.out" "$QC/i.trace")"
grep -q '^\[cas\] testmeta=bigtest HIT okey=' "$QC/i.trace" || fail "(21i) expected testmeta HIT after --drop-testbin: $(cat "$QC/i.trace")"
grep -q '^\[cas\] test=bigtest MISS bin=.* obj=HIT' "$QC/i.trace" || fail "(21i) expected obj=HIT relink: $(cat "$QC/i.trace")"
if grep -q '^\[cas\] test=bigtest chunks=' "$QC/i.trace"; then
  fail "(21i) must not run QBE after --drop-testbin: $(cat "$QC/i.trace")"
fi
grep -q '"passed":2' "$QC/i.out" && grep -q '"failed":0' "$QC/i.out" || fail "(21i) expected 2 passing tests: $(cat "$QC/i.out")"
# Negative control: a test added after packing misses the kept entry.
cp "$QC/pkg/src/big_test.pion" "$QC/big_test.pion.orig"
printf 'test "chunk_gamma" {\n  debug_assert(sum_helpers(5) > 0, "gamma")\n}\n' >> "$QC/pkg/src/big_test.pion"
PION_CACHE_DIR="$QCAS" "$PIONC" cache pack-ci --json --cache-dir "$QCAS" --git-dir "$QC/nogit" --drop-testbin > /dev/null || fail "(21i) second pack-ci"
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" test --jobs 4 --json --filter "chunk_gamma" "$QC/pkg" > "$QC/i2.out" 2> "$QC/i2.trace" || fail "(21i) added test failed: $(cat "$QC/i2.out" "$QC/i2.trace")"
grep -q '^\[cas\] testmeta=bigtest MISS' "$QC/i2.trace" || fail "(21i) kept testmeta must miss after a test was added: $(cat "$QC/i2.trace")"
grep -q '"passed":1' "$QC/i2.out" && grep -q '"failed":0' "$QC/i2.out" || fail "(21i) expected chunk_gamma to run: $(cat "$QC/i2.out")"
mv "$QC/big_test.pion.orig" "$QC/pkg/src/big_test.pion"

# 21j, 21f, 21g, and 21h use disjoint CAS directories and read $QC/pkg without mutating it.
(
# 21j: Single-.o test package + .reach sidecars: pack-ci --drop-ssa --drop-testbin
# drops linked test executables (and uctmp_* / transient leftovers) while keeping
# testbin/<okey>.o, testbin/<okey>.reach, ssa/<key>.reach, and testmeta/.
SM="$QC/smallpkg"
mkdir -p "$SM/src"
cat > "$SM/pion.toml" <<'EOF'
[package]
name = "smalltest"
version = "0.1.0"
EOF
cat > "$SM/src/lib.pion" <<'EOF'
pub fn add1(x : Int) -> Int {
  x + 1
}
EOF
cat > "$SM/src/small_test.pion" <<'EOF'
test "small_alpha" {
  debug_assert(add1(41) == 42, "alpha")
}
EOF
SMCAS="$QC/cas_small"
mkdir -p "$SMCAS"
e2e_seed_ccver "$SMCAS"
PION_CACHE_DIR="$SMCAS" "$PIONC" test --jobs 4 --json --write-reach "$QC/small_r1.json" "$SM" > "$QC/j0.out" 2> "$QC/j0.trace" || fail "(21j) cold smalltest failed: $(cat "$QC/j0.out" "$QC/j0.trace")"
grep -q '"passed":1' "$QC/j0.out" && grep -q '"failed":0' "$QC/j0.out" || fail "(21j) expected 1 passing test: $(cat "$QC/j0.out")"
# Seed unadoptable / transient files in testbin/ and ssa/ to verify they are still swept
mkdir -p "$SMCAS/testbin" "$SMCAS/ssa"
printf 'junk' > "$SMCAS/testbin/uctmp_0123456789abcdef.o"
printf 'junk' > "$SMCAS/testbin/fake.o.tmp.123_0123456789ab"
printf 'junk' > "$SMCAS/ssa/fake.reach.tmp.123_0123456789ab"
PCI_SM="$(PION_CACHE_DIR="$SMCAS" "$PIONC" cache pack-ci --json --cache-dir "$SMCAS" --git-dir "$QC/nogit" --drop-ssa --drop-testbin)" || fail "(21j) pack-ci: $PCI_SM"
printf '%s' "$PCI_SM" | python3 -S -c 'import json, sys; d = json.loads(sys.stdin.read().splitlines()[-1]); sys.exit(0 if "testbin" in d["removed_dirs"] and "testmeta" not in d["removed_dirs"] else "removed_dirs %s" % d["removed_dirs"])' || fail "(21j) pack-ci report: $PCI_SM"
python3 -S - "$SMCAS" <<'PY' || fail "(21j) testbin/ssa contents after pack-ci"
import os, sys
cas = sys.argv[1]
tb = sorted(os.listdir(os.path.join(cas, "testbin")))
assert any(f.endswith(".o") for f in tb) and any(f.endswith(".reach") for f in tb), tb
assert all(f.endswith((".o", ".reach")) and not f.startswith("uctmp_") and ".tmp." not in f for f in tb), tb
ssa_dir = os.path.join(cas, "ssa")
if os.path.isdir(ssa_dir):
    sf = sorted(os.listdir(ssa_dir))
    assert all(f.endswith((".syms", ".reach")) and ".tmp." not in f for f in sf), sf
PY
PION_CAS_TRACE=1 PION_CACHE_DIR="$SMCAS" "$PIONC" test --jobs 4 --json --write-reach "$QC/small_r2.json" "$SM" > "$QC/j1.out" 2> "$QC/j1.trace" || fail "(21j) warm smalltest failed: $(cat "$QC/j1.out" "$QC/j1.trace")"
grep -q '^\[cas\] testmeta=smalltest HIT okey=' "$QC/j1.trace" || fail "(21j) expected testmeta HIT on single-.o pkg: $(cat "$QC/j1.trace")"
grep -q '^\[cas\] test=smalltest MISS bin=.* obj=HIT' "$QC/j1.trace" || fail "(21j) expected obj=HIT relink on single-.o pkg: $(cat "$QC/j1.trace")"
if grep -q 'REBUILD_REACH' "$QC/j1.trace"; then fail "(21j) unexpected REBUILD_REACH after pack-ci: $(cat "$QC/j1.trace")"; fi
if grep -q '^\[cas\] test=smalltest chunks=' "$QC/j1.trace"; then fail "(21j) must not run QBE on single-.o hit: $(cat "$QC/j1.trace")"; fi
grep -q '"passed":1' "$QC/j1.out" && grep -q '"failed":0' "$QC/j1.out" || fail "(21j) expected 1 passing test on warm run: $(cat "$QC/j1.out")"
# Negative control: 1-line edit to single-.o test source MUST MISS testmeta and recompile.
printf 'test "small_beta" {\n  debug_assert(add1(1) == 2, "beta")\n}\n' >> "$SM/src/small_test.pion"
PION_CAS_TRACE=1 PION_CACHE_DIR="$SMCAS" "$PIONC" test --jobs 4 --json --filter "small_beta" "$SM" > "$QC/j2.out" 2> "$QC/j2.trace" || fail "(21j) neg ctrl failed: $(cat "$QC/j2.out" "$QC/j2.trace")"
grep -q '^\[cas\] testmeta=smalltest MISS' "$QC/j2.trace" || fail "(21j) neg ctrl must MISS testmeta: $(cat "$QC/j2.trace")"
grep -q '"passed":1' "$QC/j2.out" && grep -q '"failed":0' "$QC/j2.out" || fail "(21j) expected small_beta to pass: $(cat "$QC/j2.out")"
) > "$QC/sub_j.log" 2>&1 &
_P21J=$!

(
# 21f: Bad pins path (pins is a regular file) -> succeeds and writes 0 files to shared obj/testbin/testmeta
QCAS_BAD="$QC/cas_badpins"
mkdir -p "$QCAS_BAD/obj" "$QCAS_BAD/testbin" "$QCAS_BAD/testmeta"
e2e_seed_ccver "$QCAS_BAD"
printf 'not-a-dir\n' > "$QCAS_BAD/pins"
PION_CACHE_DIR="$QCAS_BAD" "$PIONC" test --jobs 4 --filter "chunk_alpha" "$QC/pkg" > "$QC/f.out" 2> "$QC/f.trace" || fail "(21f) bad-pins chunked test failed: $(cat "$QC/f.trace")"
python3 -S - "$QCAS_BAD" <<'PY'
import os, sys
cas = sys.argv[1]
for sub in ("obj", "testbin", "testmeta"):
    entries = os.listdir(os.path.join(cas, sub))
    assert len(entries) == 0, f"bad-pins path wrote to shared {sub}/: {entries}"
PY
) > "$QC/sub_f.log" 2>&1 &
_P21F=$!

(
# 21g: Large `pionc bench` compiles via private chunked path and passes
PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS" "$PIONC" bench --iters 1 --samples 1 --json "$QC/pkg" > "$QC/g.json" 2> "$QC/g.err" || fail "(21g) large chunked bench failed: $(cat "$QC/g.err")"
grep -q '"chunk_bench"' "$QC/g.json" || fail "(21g) missing chunk_bench in bench output: $(cat "$QC/g.json")"
grep -Eq '^\[cas\] bench=bigtest chunks=([2-9]|[1-9][0-9]+) private([[:space:]]|$)' "$QC/g.err" || fail "(21g) bench did not compile private chunks: $(cat "$QC/g.err")"
) > "$QC/sub_g.log" 2>&1 &
_P21G=$!

(
# 21h: Cold assembler path (PION_NO_DIRECT_OBJ=1) chunks the test object too
QCAS_ASM="$QC/cas_asm"
PION_NO_DIRECT_OBJ=1 PION_CAS_TRACE=1 PION_CACHE_DIR="$QCAS_ASM" "$PIONC" test --jobs 4 --filter "chunk_alpha" "$QC/pkg" > "$QC/h.out" 2> "$QC/h.trace" || fail "(21h) cold asm chunked test failed: $(cat "$QC/h.trace")"
grep -Eq '^\[cas\] test=bigtest chunks=([2-9]|[1-9][0-9]+) hit=0 ' "$QC/h.trace" || fail "(21h) expected cold asm chunk trace: $(cat "$QC/h.trace")"
ls "$QCAS_ASM"/obj/*.objs > /dev/null 2>&1 || fail "(21h) asm path wrote no objs-v2 manifest"
) > "$QC/sub_h.log" 2>&1 &
_P21H=$!

_sub_fail=0
for _pair in "21j:$_P21J:$QC/sub_j.log" "21f:$_P21F:$QC/sub_f.log" "21g:$_P21G:$QC/sub_g.log" "21h:$_P21H:$QC/sub_h.log"; do
  _rest="${_pair#*:}"
  _pid="${_rest%%:*}"
  _log="${_rest#*:}"
  if ! wait "$_pid"; then
    cat "$_log" >&2
    _sub_fail=1
  fi
done
[ "$_sub_fail" -eq 0 ] || fail "(21) parallel chunk sub-checks failed"
echo "(21) large test/bench QBE chunking + objs-v2 reuse + self-heal + --jobs 1<->4 parity + bad-pins isolation + testmeta kept by pack-ci --drop-testbin -> OK"

}

# Four balanced independent groups (~6.5-6.9s each on M5 Pro, vs 16.5s macOS
# pair / 26.5s Linux serial): every group gets its own TMP_DIR & PION_CACHE_DIR.
tm_group_1() {
  workspace_cases
}

tm_group_2() {
  win_dot_cases
  none_fb_and_embed_none_cases
  chunk_cases
}

tm_group_3() {
  zero_stub_cases
  dot_lib_cases
  embed_and_stub_cases
}

tm_group_4() {
  rtlink_and_extlink_and_prodchk_cases
}

run_groups tm_group_1 tm_group_2 tm_group_3 tm_group_4
echo "PASS: testmeta_cas"
