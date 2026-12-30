#!/bin/sh
# Track 48 E2E suite:
# `reach-v2` sidecars, `--write-reach`, `--affected-from`, `--explain`,
# `--allow-unverified-baseline`, overwrite protection, `env_fp` fail-closed
# negatives, opaque native C callback/export-data roots, 0-selected link skip,
# and warm `testmeta` HIT `reach_missing` rebuild without QBE.
set -eu
# This suite counts links, test-binary runs, batches and CAS files: run every
# test (the `testres/` cache would serve unchanged pure passes without them).
export PION_NO_TEST_CACHE=1

PIONC="${1:?usage: run_e2e.sh <pionc>}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
BASE_TMP="$(mktemp -d)"
TMP_DIR="$BASE_TMP"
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
        mkdir -p "$TMP_DIR"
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
    mkdir -p "$_rg_dir"
    (
      TMP_DIR="$_rg_dir"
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

group_a() {
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
echo "=== [6/6] Opaque native C callback / export data / link_input_incomplete / dep link.test isolation ==="
NAT="$TMP_DIR/nat_ws"
mkdir -p "$NAT/dep_c" "$NAT/app_c"
cat > "$NAT/pion.toml" <<'EOF'
[workspace]
members = ["dep_c", "app_c"]
EOF
cat > "$NAT/dep_c/pion.toml" <<'EOF'
[package]
name = "dep_c"
version = "0.1.0"

[link.test]
flags = ["-Wl,--as-needed"]
EOF
cat > "$NAT/dep_c/lib.pion" <<'EOF'
pub fn dep_val() -> Int { 7 }
test "dep_c_t" { if dep_val() != 7 { panic("bad") } }
EOF
cat > "$NAT/app_c/pion.toml" <<'EOF'
[package]
name = "app_c"
version = "0.1.0"

[dependencies]
dep_c = { path = "../dep_c" }

[link]
c_sources = ["helper.c"]
EOF
cat > "$NAT/app_c/helper.c" <<'EOF'
#include <stdint.h>
extern int64_t pion_c_cb(void);
int64_t c_call_pion(void) { return pion_c_cb(); }
EOF
cat > "$NAT/app_c/main.pion" <<'EOF'
extern "C" fn c_call_pion() -> Int64 = "c_call_pion"

pub extern "C" fn pion_c_cb() -> Int64 = "pion_c_cb" {
  42L
}

pub fn other_fn() -> Int { 1 }

test "t_cb" {
  if (unsafe { c_call_pion() }) != 42L { panic("bad") }
}

test "t_other" {
  if other_fn() != 1 { panic("bad") }
}
EOF
NAT_SNAP="$TMP_DIR/nat_snap.json"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$NAT_SNAP" "$NAT/app_c" >/dev/null

# (a) Dep's [link.test] change does NOT affect app_c!
cat > "$NAT/dep_c/pion.toml" <<'EOF'
[package]
name = "dep_c"
version = "0.1.0"

[link.test]
flags = ["-Wl,--no-as-needed"]
EOF
NAT_ISO="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$NAT_SNAP" --json "$NAT/app_c")"
python3 -SI - "$NAT_ISO" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
p = d["selection"]["packages"][0]
assert p["fallback_reason"] is None and p["selected"] == 0, p
PY

# (b) Edit ONLY other_fn -> ONLY t_other selected (NOT t_cb!).
python3 -SI - "$NAT/app_c/main.pion" <<'PY'
import sys
p = sys.argv[1]
txt = open(p).read()
new_txt = txt.replace("pub fn other_fn() -> Int { 1 }", "pub fn other_fn() -> Int { 2 - 1 }")
assert new_txt != txt
open(p, "w").write(new_txt)
PY
NAT_ONE="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$NAT_SNAP" --explain --json "$NAT/app_c")"
python3 -SI - "$NAT_ONE" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
p = d["selection"]["packages"][0]
assert p["fallback_reason"] is None and p["selected"] == 1 and p["skipped"] == 1, p
assert [w["name"] for w in d["selection"]["why"]] == ["t_other"], d["selection"]["why"]
PY

# (c) Edit pub extern "C" fn pion_c_cb (C .o unchanged) -> MUST select t_cb!
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$NAT_SNAP" "$NAT/app_c" >/dev/null
python3 -SI - "$NAT/app_c/main.pion" <<'PY'
import sys
p = sys.argv[1]
txt = open(p).read()
new_txt = txt.replace("42L\n}", "43L - 1L\n}")
assert new_txt != txt
open(p, "w").write(new_txt)
PY
NAT_CB="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$NAT_SNAP" --json "$NAT/app_c")"
python3 -SI - "$NAT_CB" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
p = d["selection"]["packages"][0]
assert p["fallback_reason"] is None and p["selected"] == 2, p
PY

# (d) An edit of helper.c that compiles to the same object changes nothing;
# one that makes another object -> env_changed fallback!
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$NAT_SNAP" "$NAT/app_c" >/dev/null
for NAT_EDIT in 'none:0:return pion_c_cb(); /* same object */' 'env_changed:2:volatile int64_t v = pion_c_cb(); return v;'; do
  cat > "$NAT/app_c/helper.c" <<EOF
#include <stdint.h>
extern int64_t pion_c_cb(void);
int64_t c_call_pion(void) { ${NAT_EDIT#*:*:} }
EOF
  NAT_CCHG="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$NAT_SNAP" --json "$NAT/app_c")"
  python3 -SI - "$NAT_CCHG" "$NAT_EDIT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
reason, selected, _ = sys.argv[2].split(":", 2)
p = d["selection"]["packages"][0]
assert (p["fallback_reason"] or "none", p["selected"]) == (reason, int(selected)), (sys.argv[2], p)
PY
done

# (e) @response-file in [link] flags -> link_input_incomplete fallback!
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$NAT_SNAP" "$NAT/app_c" >/dev/null
printf '\n' > "$NAT/app_c/extra.rsp"
cat >> "$NAT/app_c/pion.toml" <<EOF
flags = ["@$NAT/app_c/extra.rsp"]
EOF
NAT_RSP="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$NAT_SNAP" --json "$NAT/app_c")"
python3 -SI - "$NAT_RSP" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
p = d["selection"]["packages"][0]
assert p["fallback_reason"] == "link_input_incomplete" and p["selected"] == 2, p
PY

# (f) Merged search_paths + libs across specs -> link_input_incomplete fallback!
cat > "$NAT/app_c/pion.toml" <<'EOF'
[package]
name = "app_c"
version = "0.1.0"

[dependencies]
dep_c = { path = "../dep_c" }

[link]
c_sources = ["helper.c"]
search_paths = ["."]
libs = ["m"]
EOF
NAT_SP="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$NAT_SNAP" --json "$NAT/app_c")"
python3 -SI - "$NAT_SP" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
p = d["selection"]["packages"][0]
assert p["fallback_reason"] == "link_input_incomplete" and p["selected"] == 2, p
PY

# (g) Unchanged C reading changed Pion `export data` (from depc) by link name -> MUST select!
mkdir -p "$NAT/depc"
cat > "$NAT/pion.toml" <<'EOF'
[workspace]
members = ["depc", "app_c"]
EOF
cat > "$NAT/depc/pion.toml" <<'EOF'
[package]
name = "depc"
version = "0.1.0"
EOF
cat > "$NAT/depc/lib.pion" <<'EOF'
pub let SHARED_MAGIC : Int64 = 10L
pub fn dep_val() -> Int { 7 }
test "depc_t" { if dep_val() != 7 { panic("bad") } }
EOF
cat > "$NAT/app_c/pion.toml" <<'EOF'
[package]
name = "app_c"
version = "0.1.0"

[dependencies]
depc = { path = "../depc" }
EOF
cat > "$NAT/app_c/main.pion" <<'EOF'
import "depc"
pub fn other_fn() -> Int { depc::dep_val() }
test "t_probe" { if other_fn() != 7 { panic("bad") } }
EOF
# Discover the exact link symbol of depc's exported data (portable across Linux/macOS).
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --no-run "$NAT/app_c" >/dev/null
EXP_DATA_SYM="$(nm "$CAS_DIR/obj/"*.o 2>/dev/null | sed -n 's/.* [A-Za-z] _*\(pion_.*const_SHARED_MAGIC\)$/\1/p' | head -n 1)"
[ -n "$EXP_DATA_SYM" ] || { echo "FAIL: could not locate exported data symbol for SHARED_MAGIC" >&2; exit 1; }
cat > "$NAT/app_c/pion.toml" <<'EOF'
[package]
name = "app_c"
version = "0.1.0"

[dependencies]
depc = { path = "../depc" }

[link]
c_sources = ["helper.c"]
EOF
cat > "$NAT/app_c/helper.c" <<EOF
#include <stdint.h>
extern int64_t pion_c_cb(void);
extern int64_t ${EXP_DATA_SYM};
int64_t c_call_pion(void) { return pion_c_cb() + ${EXP_DATA_SYM}; }
EOF
cat > "$NAT/app_c/main.pion" <<'EOF'
import "depc"

extern "C" fn c_call_pion() -> Int64 = "c_call_pion"

pub extern "C" fn pion_c_cb() -> Int64 = "pion_c_cb" {
  42L
}

pub fn other_fn() -> Int { depc::dep_val() }

test "t_cb" {
  if (unsafe { c_call_pion() }) != 52L { panic("bad") }
}

test "t_other" {
  if other_fn() != 7 { panic("bad") }
}
EOF
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$NAT_SNAP" "$NAT/app_c" >/dev/null
# Edit ONLY depc's exported constant value (helper.c .o unchanged, app_c/main.pion unchanged) -> MUST select and fail!
cat > "$NAT/depc/lib.pion" <<'EOF'
pub let SHARED_MAGIC : Int64 = 20L
pub fn dep_val() -> Int { 7 }
test "depc_t" { if dep_val() != 7 { panic("bad") } }
EOF
NAT_DATA_RC=0
NAT_DATA="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$NAT_SNAP" --json "$NAT/app_c")" || NAT_DATA_RC=$?
python3 -SI - "$NAT_DATA" "$NAT_DATA_RC" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert int(sys.argv[2]) != 0, d
p = d["selection"]["packages"][0]
assert p["fallback_reason"] is None and p["selected"] == 2, p
PY
# Case (g) is the first internal-symbol guard: helper.c reads the compiler-internal
# data symbol, so the C-stub scan restores the internal export data roots.

# The cases below pin the internal-symbol rule (SPEC.md, FFI boundary contract):
# compiler-internal `export data` roots leave `opaque_exports_fp` only while no
# C stub of the link names `pion_pkg_*`, `pion_const_*` or `pion_consts_inited*`.
# Each runs `app_c` (t_cb calls C, which calls back `pion_c_cb`; t_other is pure
# Pion) against a fresh baseline, then edits only `depc`.
# nat_case <helper.c body> <depc lib.pion body> <app_c main.pion body> <edited depc lib.pion body>
nat_case() {
  printf '%s\n' "$1" > "$NAT/app_c/helper.c"
  printf '%s\n' "$2" > "$NAT/depc/lib.pion"
  printf '%s\n' "$3" > "$NAT/app_c/main.pion"
  PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$NAT_SNAP" "$NAT/app_c" > /dev/null
  printf '%s\n' "$4" > "$NAT/depc/lib.pion"
  NAT_CASE_RC=0
  NAT_CASE="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$NAT_SNAP" --explain --json "$NAT/app_c")" || NAT_CASE_RC=$?
}
# nat_check <expected rc: 0|nonzero> <expected selected> <expected why names, comma-separated>
nat_check() {
  python3 -SI - "$NAT_CASE" "$NAT_CASE_RC" "$1" "$2" "$3" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
rc, want_rc, want_sel, want_why = int(sys.argv[2]), sys.argv[3], int(sys.argv[4]), sys.argv[5]
assert (rc == 0) == (want_rc == "0"), (rc, d)
p = d["selection"]["packages"][0]
assert p["fallback_reason"] is None and p["selected"] == want_sel, p
names = sorted(w["name"] for w in d["selection"]["why"])
assert names == sorted(n for n in want_why.split(",") if n), (names, want_why)
PY
}
NAT_MAIN_CB='import "depc"

extern "C" fn c_call_pion() -> Int64 = "c_call_pion"

pub extern "C" fn pion_c_cb() -> Int64 = "pion_c_cb" {
  42L
}

pub fn other_fn() -> Int { depc::dep_val() }

test "t_cb" {
  if (unsafe { c_call_pion() }) != 52L { panic("bad") }
}

test "t_other" {
  if other_fn() != 7 { panic("bad") }
}'
NAT_CLEAN_C='#include <stdint.h>
extern int64_t pion_c_cb(void);
int64_t c_call_pion(void) { return pion_c_cb() + 10; }'
nat_depc() {
  printf 'pub let SHARED_MAGIC : Int64 = %s\npub fn dep_val() -> Int { 7 }\ntest "depc_t" { if dep_val() != 7 { panic("bad") } }' "$1"
}

# (h) A stub that only names the internal symbol in a string (a `dlsym` key) and
# never reads it -> the scan still restores the internal roots: both tests run.
nat_case "#include <stdint.h>
extern int64_t pion_c_cb(void);
const char *app_c_lookup_key = \"${EXP_DATA_SYM}\";
int64_t c_call_pion(void) { return pion_c_cb() + 10; }" "$(nat_depc 10L)" "$NAT_MAIN_CB" "$(nat_depc 30L)"
nat_check 0 2 "t_cb,t_other"

# (i) Clean stub, edit an internal constant no test reaches -> nothing selected.
nat_case "$NAT_CLEAN_C" "$(nat_depc 10L)" "$NAT_MAIN_CB" "$(nat_depc 40L)"
nat_check 0 0 ""

# (j) Clean stub, a test reaches an internal constant through two Pion packages
# (app_c -> mid -> depc) -> that test is selected and goes red; t_cb is not.
mkdir -p "$NAT/mid"
cat > "$NAT/pion.toml" <<'EOF'
[workspace]
members = ["depc", "mid", "app_c"]
EOF
cat > "$NAT/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
depc = { path = "../depc" }
EOF
cat > "$NAT/mid/lib.pion" <<'EOF'
import "depc"
pub fn mid_val() -> Int64 { depc::LAYER_K + 1L }
EOF
cat > "$NAT/app_c/pion.toml" <<'EOF'
[package]
name = "app_c"
version = "0.1.0"

[dependencies]
depc = { path = "../depc" }
mid = { path = "../mid" }

[link]
c_sources = ["helper.c"]
EOF
NAT_MAIN_MID='import "depc"
import "mid"

extern "C" fn c_call_pion() -> Int64 = "c_call_pion"

pub extern "C" fn pion_c_cb() -> Int64 = "pion_c_cb" {
  42L
}

test "t_cb" {
  if (unsafe { c_call_pion() }) != 52L { panic("bad") }
}

test "t_other" {
  if mid::mid_val() != 6L { panic("bad") }
}'
nat_case "$NAT_CLEAN_C" "pub let LAYER_K : Int64 = 5L
pub fn dep_val() -> Int { 7 }" "$NAT_MAIN_MID" "pub let LAYER_K : Int64 = 6L
pub fn dep_val() -> Int { 7 }"
nat_check nonzero 1 "t_other"

# (k) Clean stub, the `extern "C" fn` callback C calls reads the edited constant ->
# the callback root carries it to every test of the link; t_cb goes red.
NAT_MAIN_KCB='import "depc"

extern "C" fn c_call_pion() -> Int64 = "c_call_pion"

pub extern "C" fn pion_c_cb() -> Int64 = "pion_c_cb" {
  depc::CB_K
}

test "t_cb" {
  if (unsafe { c_call_pion() }) != 52L { panic("bad") }
}

test "t_other" {
  if 1 + 1 != 2 { panic("bad") }
}'
nat_case "$NAT_CLEAN_C" "pub let LAYER_K : Int64 = 5L
pub let CB_K : Int64 = 42L
pub fn dep_val() -> Int { 7 }" "$NAT_MAIN_KCB" "pub let LAYER_K : Int64 = 5L
pub let CB_K : Int64 = 43L
pub fn dep_val() -> Int { 7 }"
nat_check nonzero 2 "t_cb,t_other"

# (l) Clean stub (`cstub_ref_internal == false`), edit a constant read only by
# another pure unreferenced top-level `let`'s run-time initializer (no test or
# callback reads either) -> detaches from `init_order_fp` into `pure_inits_fp`
# and selects only 1 deterministic canary test (`t_cb`).
NAT_MAIN_PURE='import "depc"

extern "C" fn c_call_pion() -> Int64 = "c_call_pion"

pub extern "C" fn pion_c_cb() -> Int64 = "pion_c_cb" {
  42L
}

test "t_cb" {
  if (unsafe { c_call_pion() }) != 52L { panic("bad") }
}

test "t_other" {
  if 1 + 1 != 2 { panic("bad") }
}'
nat_case "$NAT_CLEAN_C" "pub let LAYER_K : Int64 = 5L
let INIT_K : Int64 = 3L
let INIT_TABLE : Array[Int64] = [INIT_K, 2L]
pub fn dep_val() -> Int { 7 }" "$NAT_MAIN_PURE" "pub let LAYER_K : Int64 = 5L
let INIT_K : Int64 = 4L
let INIT_TABLE : Array[Int64] = [INIT_K, 2L]
pub fn dep_val() -> Int { 7 }"
nat_check 0 1 "t_cb"
python3 -SI - "$NAT_CASE" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
p = d["selection"]["packages"][0]
assert p["reasons"]["canary"] == 1 and p["skipped"] == 1, p
PY

# (m) Clean stub, but a `[link].objects` archive holds a GCC slim LTO object
# (`-flto`) that names the symbol only in a string. The string is compressed, so
# the LTO section names alone must restore the internal roots. Nothing pulls the
# member in: lld cannot link GCC LTO objects. Linux only, where `cc` is GCC (the
# LLVM bitcode rule is in the core unit tests).
if [ "$(uname -s)" = Linux ]; then
  printf 'const char *app_c_lookup_key = "%s";\n' "$EXP_DATA_SYM" > "$NAT/app_c/lookup.c"
  "${CC:-cc}" -flto -c "$NAT/app_c/lookup.c" -o "$NAT/app_c/lookup.o"
  ar rcs "$NAT/app_c/liblookup.a" "$NAT/app_c/lookup.o"
  printf 'objects = ["liblookup.a"]\n' >> "$NAT/app_c/pion.toml"
  NAT_LAYER="pub let LAYER_K : Int64 = 5L"  # `mid` reads it
  rm -f "$NAT_SNAP"  # `--write-reach` never replaces a file once `objects` is set
  nat_case "$NAT_CLEAN_C" "$NAT_LAYER
$(nat_depc 10L)" "$NAT_MAIN_CB" "$NAT_LAYER
$(nat_depc 30L)"
  nat_check 0 2 "t_cb,t_other"
  # The same archive without LTO data (and without the name) is no match.
  printf 'const char *app_c_lookup_key = "plain";\n' > "$NAT/app_c/lookup.c"
  "${CC:-cc}" -fno-lto -c "$NAT/app_c/lookup.c" -o "$NAT/app_c/lookup.o"
  rm -f "$NAT/app_c/liblookup.a"
  ar rcs "$NAT/app_c/liblookup.a" "$NAT/app_c/lookup.o"
  rm -f "$NAT_SNAP"  # `--write-reach` never replaces a file once `objects` is set
  nat_case "$NAT_CLEAN_C" "$NAT_LAYER
$(nat_depc 10L)" "$NAT_MAIN_CB" "$NAT_LAYER
$(nat_depc 30L)"
  nat_check 0 0 ""
fi

# ==============================================================================
}

group_b() {
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
echo "=== [7/7] R1 regressions: C transitive header, include_str embed, -Wl,--whole-archive, duplicate multi-root names ==="
# ==============================================================================

# 7(a) --write-reach pointing to transitive C #include header (cold + warm CAS both refused, 0 bytes changed)
HDR_DIR="$TMP_DIR/reg_hdr"
HDR_CAS="$TMP_DIR/reg_hdr_cas"
mkdir -p "$HDR_DIR/inc" "$HDR_CAS"
cat > "$HDR_DIR/pion.toml" <<'EOF'
[package]
name = "reg_hdr"
version = "0.1.0"

[link]
c_sources = ["shim.c"]
EOF
cat > "$HDR_DIR/inc/outer.h" <<'EOF'
#include "inner.h"
EOF
cat > "$HDR_DIR/inc/inner.h" <<'EOF'
#define REG_HDR_VAL 42L
EOF
cat > "$HDR_DIR/shim.c" <<'EOF'
#include <stdint.h>
#include "inc/outer.h"
int64_t reg_hdr_val(void) { return REG_HDR_VAL; }
EOF
cat > "$HDR_DIR/main.pion" <<'EOF'
extern "C" fn reg_hdr_val() -> Int64 = "reg_hdr_val"
test "answer" { if (unsafe { reg_hdr_val() }) != 42L { panic("bad") } }
EOF
INNER_BEFORE="$(cat "$HDR_DIR/inc/inner.h")"
# Cold CAS attempt
if PION_CACHE_DIR="$HDR_CAS" "$PIONC" test --write-reach "$HDR_DIR/inc/inner.h" "$HDR_DIR" >/dev/null 2>&1; then
  echo "FAIL: cold --write-reach allowed overwriting transitive C header" >&2
  exit 1
fi
test "$(cat "$HDR_DIR/inc/inner.h")" = "$INNER_BEFORE"
# Populate warm CAS cleanly, then warm CAS attempt
PION_CACHE_DIR="$HDR_CAS" "$PIONC" test --write-reach "$TMP_DIR/reg_hdr_ok.json" "$HDR_DIR" >/dev/null
if PION_CACHE_DIR="$HDR_CAS" "$PIONC" test --write-reach "$HDR_DIR/inc/inner.h" "$HDR_DIR" >/dev/null 2>&1; then
  echo "FAIL: warm --write-reach allowed overwriting transitive C header" >&2
  exit 1
fi
test "$(cat "$HDR_DIR/inc/inner.h")" = "$INNER_BEFORE"

# 7(b) --write-reach pointing to include_str embedded file (cold + warm CAS both refused, 0 bytes changed)
EMB_DIR="$TMP_DIR/reg_emb"
EMB_CAS="$TMP_DIR/reg_emb_cas"
mkdir -p "$EMB_DIR/data" "$EMB_CAS"
cat > "$EMB_DIR/pion.toml" <<'EOF'
[package]
name = "reg_emb"
version = "0.1.0"
EOF
printf 'hello-embedded-data\n' > "$EMB_DIR/data/msg.txt"
cat > "$EMB_DIR/main.pion" <<'EOF'
let MSG : String = include_str("data/msg.txt")
test "content" { if MSG != "hello-embedded-data\n" { panic("bad") } }
EOF
EMB_BEFORE="$(cat "$EMB_DIR/data/msg.txt")"
# Cold CAS attempt
if PION_CACHE_DIR="$EMB_CAS" "$PIONC" test --write-reach "$EMB_DIR/data/msg.txt" "$EMB_DIR" >/dev/null 2>&1; then
  echo "FAIL: cold --write-reach allowed overwriting include_str file" >&2
  exit 1
fi
test "$(cat "$EMB_DIR/data/msg.txt")" = "$EMB_BEFORE"
# Populate warm CAS cleanly, then warm CAS attempt
PION_CACHE_DIR="$EMB_CAS" "$PIONC" test --write-reach "$TMP_DIR/reg_emb_ok.json" "$EMB_DIR" >/dev/null
if PION_CACHE_DIR="$EMB_CAS" "$PIONC" test --write-reach "$EMB_DIR/data/msg.txt" "$EMB_DIR" >/dev/null 2>&1; then
  echo "FAIL: warm --write-reach allowed overwriting include_str file" >&2
  exit 1
fi
test "$(cat "$EMB_DIR/data/msg.txt")" = "$EMB_BEFORE"

# 7(c) -Wl,--whole-archive,<lib.a>,--no-whole-archive (or -Wl,-force_load,<lib.a> on macOS):
# in-place archive update MUST fail-closed with link_input_incomplete and catch test failure
ARC_DIR="$TMP_DIR/reg_arc"
ARC_CAS="$TMP_DIR/reg_arc_cas"
mkdir -p "$ARC_DIR" "$ARC_CAS"
cat > "$ARC_DIR/v1.c" <<'EOF'
#include <stdint.h>
int64_t arc_ans(void) { return 42L; }
EOF
cc -c "$ARC_DIR/v1.c" -o "$ARC_DIR/v1.o"
ar rcs "$ARC_DIR/libarc.a" "$ARC_DIR/v1.o"
if [ "$(uname -s)" = "Darwin" ]; then
  ARC_FLAG="-Wl,-force_load,${ARC_DIR}/libarc.a"
else
  ARC_FLAG="-Wl,--whole-archive,${ARC_DIR}/libarc.a,--no-whole-archive"
fi
cat > "$ARC_DIR/pion.toml" <<EOF
[package]
name = "reg_arc"
version = "0.1.0"

[link]
flags = ["${ARC_FLAG}"]
EOF
cat > "$ARC_DIR/main.pion" <<'EOF'
extern "C" fn arc_ans() -> Int64 = "arc_ans"
test "answer" { if (unsafe { arc_ans() }) != 42L { panic("unexpected answer") } }
EOF
# Writing a verified snapshot for an incomplete-link package must fail-closed; test --affected-from against a synthetic verified baseline
python3 -SI - "$TMP_DIR/reg_arc_base.json" <<'PY'
import json, sys
with open(sys.argv[1], "w") as f:
    json.dump({
        "format": "reach-snap-v2",
        "hash_mode": "noline-v1",
        "verified": True,
        "packages": [{
            "package": "reg_arc",
            "stable_id": "reg_arc",
            "env_fp": "0" * 64,
            "pure_inits_fp": "0" * 64,
            "tests": [{"name": "answer", "fp": "0" * 64}],
        }],
    }, f)
PY
# Update libarc.a in place to return 99L
cat > "$ARC_DIR/v2.c" <<'EOF'
#include <stdint.h>
int64_t arc_ans(void) { return 99L; }
EOF
cc -c "$ARC_DIR/v2.c" -o "$ARC_DIR/v2.o"
rm -f "$ARC_DIR/libarc.a"
ar rcs "$ARC_DIR/libarc.a" "$ARC_DIR/v2.o"
ARC_RC=0
ARC_OUT="$(PION_CACHE_DIR="$ARC_CAS" "$PIONC" test --affected-from "$TMP_DIR/reg_arc_base.json" --json "$ARC_DIR")" || ARC_RC=$?
python3 -SI - "$ARC_OUT" "$ARC_RC" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert int(sys.argv[2]) != 0, d
assert d["ok"] is False and d["failed"] == 1, d
p = d["selection"]["packages"][0]
assert p["fallback_reason"] == "link_input_incomplete", p
assert p["selected"] == 1 and p["skipped"] == 0, p
PY

# 7(d) Two independent root dirs with identical package name "lib": write -> readback must not baseline_corrupt
TWINS="$TMP_DIR/reg_twins"
TWINS_CAS="$TMP_DIR/reg_twins_cas"
mkdir -p "$TWINS/dir1" "$TWINS/dir2" "$TWINS_CAS"
for d in dir1 dir2; do
  cat > "$TWINS/$d/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
  cat > "$TWINS/$d/main.pion" <<'EOF'
pub fn f() -> Int { 1 }
test "same" { if f() != 1 { panic("bad") } }
EOF
done
TWINS_SNAP="$TMP_DIR/twins_snap.json"
PION_CACHE_DIR="$TWINS_CAS" "$PIONC" test --write-reach "$TWINS_SNAP" "$TWINS/dir1" "$TWINS/dir2" >/dev/null
TWINS_OUT="$(PION_CACHE_DIR="$TWINS_CAS" "$PIONC" test --affected-from "$TWINS_SNAP" --json "$TWINS/dir1" "$TWINS/dir2")"
python3 -SI - "$TWINS_SNAP" "$TWINS_OUT" <<'PY'
import json, sys
snap = json.load(open(sys.argv[1]))
sids = [p["stable_id"] for p in snap["packages"]]
assert len(sids) == 2 and len(set(sids)) == 2, sids
d = json.loads(sys.argv[2])
assert d["ok"] is True and d["total"] == 0, d
pkgs = d["selection"]["packages"]
assert len(pkgs) == 2, pkgs
for p in pkgs:
    assert p["fallback_reason"] is None, p
    assert p["candidates"] == 1 and p["selected"] == 0 and p["skipped"] == 1, p
PY

# 7(e) GNU ld implicit linker script `-Wl,inputs.ld` (no `/` and no `.a` suffix):
# updating the archive referenced inside `inputs.ld` MUST fail-closed with link_input_incomplete
if [ "$(uname -s)" = "Linux" ]; then
  LDS_DIR="$TMP_DIR/reg_ldscript"
  LDS_CAS="$TMP_DIR/reg_ldscript_cas"
  mkdir -p "$LDS_DIR" "$LDS_CAS"
  cat > "$LDS_DIR/v1.c" <<'EOF'
#include <stdint.h>
int64_t lds_ans(void) { return 42L; }
EOF
  cc -c "$LDS_DIR/v1.c" -o "$LDS_DIR/v1.o"
  ar rcs "$LDS_DIR/liblds.a" "$LDS_DIR/v1.o"
  printf 'INPUT(%s/liblds.a)\n' "$LDS_DIR" > "$LDS_DIR/inputs.ld"
  cat > "$LDS_DIR/pion.toml" <<'EOF'
[package]
name = "reg_ldscript"
version = "0.1.0"

[link]
flags = ["-Wl,inputs.ld"]
EOF
  cat > "$LDS_DIR/main.pion" <<'EOF'
extern "C" fn lds_ans() -> Int64 = "lds_ans"
test "answer" { if (unsafe { lds_ans() }) != 42L { panic("unexpected lds answer") } }
EOF
  LDS_SNAP="$TMP_DIR/reg_ldscript_base.json"
  # --write-reach MUST refuse to write a verified snapshot when link_input_incomplete
  if (cd "$LDS_DIR" && PION_CACHE_DIR="$LDS_CAS" "$PIONC" test --write-reach "$LDS_SNAP" "$LDS_DIR" >/dev/null 2>&1); then
    echo "FAIL: --write-reach accepted implicit linker script -Wl,inputs.ld" >&2
    exit 1
  fi
  python3 -SI - "$LDS_SNAP" <<'PY'
import json, sys
with open(sys.argv[1], "w") as f:
    json.dump({
        "format": "reach-snap-v2",
        "hash_mode": "noline-v1",
        "verified": True,
        "packages": [{
            "package": "reg_ldscript",
            "stable_id": "reg_ldscript",
            "env_fp": "0" * 64,
            "pure_inits_fp": "0" * 64,
            "tests": [{"name": "answer", "fp": "0" * 64}],
        }],
    }, f)
PY
  cat > "$LDS_DIR/v2.c" <<'EOF'
#include <stdint.h>
int64_t lds_ans(void) { return 99L; }
EOF
  cc -c "$LDS_DIR/v2.c" -o "$LDS_DIR/v2.o"
  rm -f "$LDS_DIR/liblds.a"
  ar rcs "$LDS_DIR/liblds.a" "$LDS_DIR/v2.o"
  LDS_RC=0
  LDS_OUT="$(cd "$LDS_DIR" && PION_CACHE_DIR="$LDS_CAS" "$PIONC" test --affected-from "$LDS_SNAP" --json "$LDS_DIR")" || LDS_RC=$?
  python3 -SI - "$LDS_OUT" "$LDS_RC" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert int(sys.argv[2]) != 0, d
assert d["ok"] is False and d["failed"] == 1, d
p = d["selection"]["packages"][0]
assert p["fallback_reason"] == "link_input_incomplete", p
assert p["selected"] == 1 and p["skipped"] == 0, p
PY
fi

# 7(f) inputs_incomplete TOCTOU no-clobber: target file created during test run MUST NOT be overwritten
NC_DIR="$TMP_DIR/reg_noclobber"
NC_CAS="$TMP_DIR/reg_noclobber_cas"
mkdir -p "$NC_DIR" "$NC_CAS"
cat > "$NC_DIR/pion.toml" <<'EOF'
[package]
name = "reg_noclobber"
version = "0.1.0"

[link]
c_sources = ["shim.c"]
libs = ["m"]
EOF
cat > "$NC_DIR/shim.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
int64_t nc_create_target(void) {
  const char *p = getenv("REG_NC_SNAP");
  if (!p) return 0;
  FILE *f = fopen(p, "wb");
  if (!f) return 0;
  fputs("CREATED_DURING_TEST\n", f);
  fclose(f);
  return 1;
}
EOF
cat > "$NC_DIR/main.pion" <<'EOF'
extern "C" fn nc_create_target() -> Int64 = "nc_create_target"
test "create_during_run" { if (unsafe { nc_create_target() }) != 1L { panic("failed to create") } }
EOF
NC_SNAP="$TMP_DIR/nc_race_target.json"
rm -f "$NC_SNAP"
NC_RC=0
NC_OUT="$(REG_NC_SNAP="$NC_SNAP" PION_CACHE_DIR="$NC_CAS" "$PIONC" test --write-reach "$NC_SNAP" --json "$NC_DIR")" || NC_RC=$?
python3 -SI - "$NC_OUT" "$NC_RC" "$NC_SNAP" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert int(sys.argv[2]) == 4 and d["ok"] is False and d["passed"] == 1 and d["failed"] == 0, d
assert "refusing to overwrite" in d["reach_snapshot"]["error"], d
assert open(sys.argv[3]).read() == "CREATED_DURING_TEST\n"
PY

# 7(g) External `[link].objects` GNU ld `INPUT(...)` script (`libexample.so`) and
# 7(h) External `[link].objects` GNU thin archive (`ar rcT libthin.a`):
# both MUST refuse `--write-reach` and fail-closed on `--affected-from` with `link_input_incomplete`
if [ "$(uname -s)" = "Linux" ]; then
  OBJ_SCR="$TMP_DIR/reg_obj_script"
  OBJ_SCR_CAS="$TMP_DIR/reg_obj_script_cas"
  mkdir -p "$OBJ_SCR" "$OBJ_SCR_CAS"
  cat > "$OBJ_SCR/v1.c" <<'EOF'
#include <stdint.h>
int64_t obj_scr_ans(void) { return 42L; }
EOF
  cc -c "$OBJ_SCR/v1.c" -o "$OBJ_SCR/v1.o"
  ar rcs "$OBJ_SCR/libreal.a" "$OBJ_SCR/v1.o"
  printf 'INPUT(%s/libreal.a)\n' "$OBJ_SCR" > "$OBJ_SCR/libexample.so"
  cat > "$OBJ_SCR/pion.toml" <<'EOF'
[package]
name = "reg_obj_script"
version = "0.1.0"

[link]
objects = ["libexample.so"]
EOF
  cat > "$OBJ_SCR/main.pion" <<'EOF'
extern "C" fn obj_scr_ans() -> Int64 = "obj_scr_ans"
test "answer" { if (unsafe { obj_scr_ans() }) != 42L { panic("unexpected obj_scr answer") } }
EOF
  OBJ_SCR_SNAP="$TMP_DIR/reg_obj_script_base.json"
  if PION_CACHE_DIR="$OBJ_SCR_CAS" "$PIONC" test --write-reach "$OBJ_SCR_SNAP" "$OBJ_SCR" >/dev/null 2>&1; then
    echo "FAIL: --write-reach accepted [link].objects linker script libexample.so" >&2
    exit 1
  fi
  python3 -SI - "$OBJ_SCR_SNAP" <<'PY'
import json, sys
with open(sys.argv[1], "w") as f:
    json.dump({
        "format": "reach-snap-v2",
        "hash_mode": "noline-v1",
        "verified": True,
        "packages": [{
            "package": "reg_obj_script",
            "stable_id": "reg_obj_script",
            "env_fp": "0" * 64,
            "pure_inits_fp": "0" * 64,
            "tests": [{"name": "answer", "fp": "0" * 64}],
        }],
    }, f)
PY
  cat > "$OBJ_SCR/v2.c" <<'EOF'
#include <stdint.h>
int64_t obj_scr_ans(void) { return 99L; }
EOF
  cc -c "$OBJ_SCR/v2.c" -o "$OBJ_SCR/v2.o"
  rm -f "$OBJ_SCR/libreal.a"
  ar rcs "$OBJ_SCR/libreal.a" "$OBJ_SCR/v2.o"
  OBJ_SCR_RC=0
  OBJ_SCR_OUT="$(PION_CACHE_DIR="$OBJ_SCR_CAS" "$PIONC" test --affected-from "$OBJ_SCR_SNAP" --json "$OBJ_SCR")" || OBJ_SCR_RC=$?
  python3 -SI - "$OBJ_SCR_OUT" "$OBJ_SCR_RC" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert int(sys.argv[2]) != 0, d
assert d["ok"] is False and d["failed"] == 1, d
p = d["selection"]["packages"][0]
assert p["fallback_reason"] == "link_input_incomplete", p
assert p["selected"] == 1 and p["skipped"] == 0, p
PY

  # 7(h) GNU thin archive (`ar rcT libthin.a`) in `[link].objects`
  OBJ_THIN="$TMP_DIR/reg_obj_thin"
  OBJ_THIN_CAS="$TMP_DIR/reg_obj_thin_cas"
  mkdir -p "$OBJ_THIN" "$OBJ_THIN_CAS"
  cat > "$OBJ_THIN/member.c" <<'EOF'
#include <stdint.h>
int64_t obj_thin_ans(void) { return 42L; }
EOF
  cc -c "$OBJ_THIN/member.c" -o "$OBJ_THIN/member.o"
  ar rcT "$OBJ_THIN/libthin.a" "$OBJ_THIN/member.o"
  cat > "$OBJ_THIN/pion.toml" <<'EOF'
[package]
name = "reg_obj_thin"
version = "0.1.0"

[link]
objects = ["libthin.a"]
EOF
  cat > "$OBJ_THIN/main.pion" <<'EOF'
extern "C" fn obj_thin_ans() -> Int64 = "obj_thin_ans"
test "answer" { if (unsafe { obj_thin_ans() }) != 42L { panic("unexpected obj_thin answer") } }
EOF
  OBJ_THIN_SNAP="$TMP_DIR/reg_obj_thin_base.json"
  if PION_CACHE_DIR="$OBJ_THIN_CAS" "$PIONC" test --write-reach "$OBJ_THIN_SNAP" "$OBJ_THIN" >/dev/null 2>&1; then
    echo "FAIL: --write-reach accepted [link].objects thin archive libthin.a" >&2
    exit 1
  fi
  python3 -SI - "$OBJ_THIN_SNAP" <<'PY'
import json, sys
with open(sys.argv[1], "w") as f:
    json.dump({
        "format": "reach-snap-v2",
        "hash_mode": "noline-v1",
        "verified": True,
        "packages": [{
            "package": "reg_obj_thin",
            "stable_id": "reg_obj_thin",
            "env_fp": "0" * 64,
            "pure_inits_fp": "0" * 64,
            "tests": [{"name": "answer", "fp": "0" * 64}],
        }],
    }, f)
PY
  cat > "$OBJ_THIN/member.c" <<'EOF'
#include <stdint.h>
int64_t obj_thin_ans(void) { return 99L; }
EOF
  cc -c "$OBJ_THIN/member.c" -o "$OBJ_THIN/member.o"
  OBJ_THIN_RC=0
  OBJ_THIN_OUT="$(PION_CACHE_DIR="$OBJ_THIN_CAS" "$PIONC" test --affected-from "$OBJ_THIN_SNAP" --json "$OBJ_THIN")" || OBJ_THIN_RC=$?
  python3 -SI - "$OBJ_THIN_OUT" "$OBJ_THIN_RC" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert int(sys.argv[2]) != 0, d
assert d["ok"] is False and d["failed"] == 1, d
p = d["selection"]["packages"][0]
assert p["fallback_reason"] == "link_input_incomplete", p
assert p["selected"] == 1 and p["skipped"] == 0, p
PY
fi

# 7(i) Verified plain static archive in `[link].objects`: cross-checkout `env_fp`
# identity, `--write-reach` writes `"verified": true`, `--affected-from` skips
# unaffected tests (`fallback_reason: null`), and changing archive bytes triggers
# `env_changed` and reruns.
OBJ_OK_A="$TMP_DIR/reg_obj_ok_checkout_a"
OBJ_OK_B="$TMP_DIR/reg_obj_ok_checkout_b"
OBJ_OK_CAS="$TMP_DIR/reg_obj_ok_cas"
mkdir -p "$OBJ_OK_A" "$OBJ_OK_B" "$OBJ_OK_CAS"
cat > "$OBJ_OK_A/v1.c" <<'EOF'
#include <stdint.h>
int64_t obj_ok_ans(void) { return 42L; }
EOF
cc -c "$OBJ_OK_A/v1.c" -o "$OBJ_OK_A/v1.o"
ar rcs "$OBJ_OK_A/libplain.a" "$OBJ_OK_A/v1.o"
cp "$OBJ_OK_A/libplain.a" "$OBJ_OK_B/libplain.a"
for DIR in "$OBJ_OK_A" "$OBJ_OK_B"; do
  cat > "$DIR/pion.toml" <<'EOF'
[package]
name = "reg_obj_ok"
version = "0.1.0"

[link]
objects = ["libplain.a"]
EOF
  cat > "$DIR/main.pion" <<'EOF'
extern "C" fn obj_ok_ans() -> Int64 = "obj_ok_ans"
test "t_static" { if (unsafe { obj_ok_ans() }) != 42L { panic("bad ans") } }
test "t_other" { if 2 + 2 != 4 { panic("bad math") } }
EOF
done
OBJ_OK_SNAP="$TMP_DIR/reg_obj_ok_base.json"
PION_CACHE_DIR="$OBJ_OK_CAS" "$PIONC" test --write-reach "$OBJ_OK_SNAP" "$OBJ_OK_A" >/dev/null
python3 -SI - "$OBJ_OK_SNAP" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["verified"] is True, s
assert len(s["packages"]) == 1 and len(s["packages"][0]["tests"]) == 2, s
PY
# Run from a different checkout path: env_fp must match and skip both unchanged tests.
OBJ_OK_HIT="$(PION_CACHE_DIR="$OBJ_OK_CAS" "$PIONC" test --affected-from "$OBJ_OK_SNAP" --json "$OBJ_OK_B")"
python3 -SI - "$OBJ_OK_HIT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["failed"] == 0, d
p = d["selection"]["packages"][0]
assert p["fallback_reason"] is None and p["candidates"] == 2 and p["selected"] == 0 and p["skipped"] == 2, p
PY
# Mutate archive content in checkout B: env_changed must force full rerun and catch failure.
cat > "$OBJ_OK_B/v2.c" <<'EOF'
#include <stdint.h>
int64_t obj_ok_ans(void) { return 99L; }
EOF
cc -c "$OBJ_OK_B/v2.c" -o "$OBJ_OK_B/v2.o"
rm -f "$OBJ_OK_B/libplain.a"
ar rcs "$OBJ_OK_B/libplain.a" "$OBJ_OK_B/v2.o"
OBJ_OK_RC=0
OBJ_OK_CHG="$(PION_CACHE_DIR="$OBJ_OK_CAS" "$PIONC" test --affected-from "$OBJ_OK_SNAP" --json "$OBJ_OK_B")" || OBJ_OK_RC=$?
python3 -SI - "$OBJ_OK_CHG" "$OBJ_OK_RC" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert int(sys.argv[2]) != 0 and d["ok"] is False and d["failed"] == 1, d
p = d["selection"]["packages"][0]
assert p["fallback_reason"] == "env_changed" and p["selected"] == 2 and p["skipped"] == 0, p
PY

# 7(j) A git dependency at a revision whose sources are the same keeps every
# test: its C stub includes a header outside its package, so the stub's CAS key
# holds the checkout's path and the stub is compiled again, to the same bytes.
# An edited C source, an edited outside header and another `cc_flags` each make
# another object, and every test runs.
GR="$TMP_DIR/reg_git_rev"
GR_REPO="$GR/repo"
GR_APP="$GR/app"
mkdir -p "$GR_REPO/packages/cdep" "$GR_REPO/packages/shared" "$GR_APP"
cat > "$GR_REPO/packages/shared/base.h" <<'EOF'
#define BASE 40
EOF
cat > "$GR_REPO/packages/cdep/stub.c" <<'EOF'
#include <stdint.h>
#include "../shared/base.h"
#ifndef EXTRA
#define EXTRA 2
#endif
int64_t gr_answer(void) { return BASE + EXTRA; }
EOF
gr_manifest() { # gr_manifest <extra [link] lines>
  printf '[package]\nname = "cdep"\nversion = "0.1.0"\n\n[link]\nc_sources = ["stub.c"]\n%s' "$1" > "$GR_REPO/packages/cdep/pion.toml"
}
gr_manifest ''
cat > "$GR_REPO/packages/cdep/lib.pion" <<'EOF'
extern "C" fn gr_answer() -> Int64 = "gr_answer"
pub fn answer() -> Int64 { unsafe { gr_answer() } }
EOF
git init -q "$GR_REPO"
printf '[maintenance]\n\tauto = false\n[gc]\n\tauto = 0\n' >> "$GR_REPO/.git/config"
gr_commit() { # commit the working tree, print the revision
  git -C "$GR_REPO" add -A
  git -C "$GR_REPO" -c user.email=test@example.com -c user.name=Test -c commit.gpgsign=false commit -q --allow-empty -m "$1"
  git -C "$GR_REPO" rev-parse HEAD
}
gr_pin() {
  cat > "$GR_APP/pion.toml" <<EOF
[package]
name = "gr_app"
version = "0.1.0"

[dependencies]
cdep = { git = "file://$GR_REPO", rev = "$1", subdir = "packages/cdep" }

[native]
allow_deps = ["cdep"]
EOF
}
cat > "$GR_APP/main.pion" <<'EOF'
import "cdep"
test "t_answer" { if cdep::answer() != 42L { panic("bad answer") } }
test "t_other" { if 2 + 2 != 4 { panic("bad math") } }
EOF
gr_test() { # gr_test <label> <expected fallback_reason or none> <expected selected> <expected failed>
  gr_rc=0
  PION_GIT_CACHE_DIR="$GR/git" PION_CACHE_DIR="$GR/cas" PION_CAS_TRACE=1 \
    "$PIONC" test --affected-from "$GR/base.json" --json "$GR_APP" > "$GR/out.json" 2> "$GR/trace" || gr_rc=$?
  python3 -SI - "$GR/out.json" "$GR/trace" "$gr_rc" "$@" <<'PY'
import json, sys
out, trace, rc, label, reason, selected, failed = sys.argv[1:]
d = json.load(open(out))
p = d["selection"]["packages"][0]
got = (p["fallback_reason"] or "none", p["candidates"], p["selected"], d["failed"], int(rc) != 0)
assert got == (reason, 2, int(selected), int(failed), int(failed) != 0), (label, got, d)
# Every step reaches the C compiler: what is skipped is the tests.
stub = [l for l in open(trace) if "cstub=" in l]
assert stub and not any(" HIT" in l for l in stub), (label, stub)
PY
}
gr_pin "$(gr_commit base)"
PION_GIT_CACHE_DIR="$GR/git" PION_CACHE_DIR="$GR/cas" "$PIONC" test --write-reach "$GR/base.json" "$GR_APP" > /dev/null
gr_pin "$(gr_commit "same sources")"
gr_test same-sources none 0 0
echo '#define BASE 41' > "$GR_REPO/packages/shared/base.h"
gr_pin "$(gr_commit "outside header")"
gr_test outside-header env_changed 2 1
echo '#define BASE 40' > "$GR_REPO/packages/shared/base.h"
gr_manifest 'cc_flags = ["-DEXTRA=3"]
'
gr_pin "$(gr_commit "cc_flags")"
gr_test cc-flags env_changed 2 1
gr_manifest ''
printf '%s\n' '#include <stdint.h>' '#include "../shared/base.h"' 'int64_t gr_answer(void) { return BASE + 1; }' > "$GR_REPO/packages/cdep/stub.c"
gr_pin "$(gr_commit "C source")"
gr_test c-source env_changed 2 1

}

group_c() {
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
echo "=== [1/6] CLI validation, bare .pion / wasm32 rejection & zero-intrusion default ==="
cat > "$TMP_DIR/bare.pion" <<'EOF'
test "bare" {
  if 1 + 1 != 2 { panic("bad") }
}
EOF
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$TMP_DIR/b.json" "$TMP_DIR/bare.pion" >/dev/null 2>&1; then
  echo "FAIL: bare .pion must reject --write-reach" >&2; exit 1
fi
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$TMP_DIR/b.json" "$TMP_DIR/bare.pion" >/dev/null 2>&1; then
  echo "FAIL: bare .pion must reject --affected-from" >&2; exit 1
fi

# Workspace fixture: root workspace with `dep_lib` and `app_pkg`
WS="$TMP_DIR/ws"
mkdir -p "$WS/dep_lib" "$WS/app_pkg"
cat > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["dep_lib", "app_pkg"]
EOF
cat > "$WS/dep_lib/pion.toml" <<'EOF'
[package]
name = "dep_lib"
version = "0.1.0"
EOF
cat > "$WS/dep_lib/lib.pion" <<'EOF'
pub fn add_one(x : Int) -> Int {
  x + 1
}

pub fn mul_two(x : Int) -> Int {
  x * 2
}

test "dep_add" {
  if add_one(1) != 2 { panic("bad") }
}
EOF
cat > "$WS/app_pkg/pion.toml" <<'EOF'
[package]
name = "app_pkg"
version = "0.1.0"

[dependencies]
dep_lib = { path = "../dep_lib" }
EOF
cat > "$WS/app_pkg/main.pion" <<'EOF'
import "dep_lib"

pub fn use_add(x : Int) -> Int {
  dep_lib::add_one(x)
}

pub fn use_mul(x : Int) -> Int {
  dep_lib::mul_two(x)
}

test "app_add" {
  if use_add(4) != 5 { panic("bad") }
}

test "app_mul" {
  if use_mul(4) != 8 { panic("bad") }
}
EOF

# Reject wasm32 and invalid flag combinations.
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --target wasm32 --write-reach "$TMP_DIR/w.json" "$WS" >/dev/null 2>&1; then
  echo "FAIL: --target wasm32 must reject --write-reach" >&2; exit 1
fi
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$TMP_DIR/w.json" --filter "app" "$WS" >/dev/null 2>&1; then
  echo "FAIL: --write-reach + --filter must fail" >&2; exit 1
fi
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --allow-unverified-baseline --write-reach "$TMP_DIR/w.json" "$WS" >/dev/null 2>&1; then
  echo "FAIL: --allow-unverified-baseline without --affected-from must fail" >&2; exit 1
fi
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --explain "$WS" >/dev/null 2>&1; then
  echo "FAIL: --explain without --affected-from must fail" >&2; exit 1
fi

# Default run (no new flags): 0 `.reach` files in fresh CAS, deterministic JSON.
CAS_ZERO="$TMP_DIR/cas_zero"
mkdir -p "$CAS_ZERO"
DEF_JSON_1="$(PION_CACHE_DIR="$CAS_ZERO" "$PIONC" test --json "$WS")"
DEF_JSON_2="$(PION_CACHE_DIR="$CAS_ZERO" "$PIONC" test --json "$WS")"
[ "$DEF_JSON_1" = "$DEF_JSON_2" ] || { echo "FAIL: default --json non-deterministic" >&2; exit 1; }
REACH_CNT="$(find "$CAS_ZERO" -name '*.reach' 2>/dev/null | wc -l | tr -d ' ')"
[ "$REACH_CNT" = "0" ] || { echo "FAIL: default run wrote $REACH_CNT .reach files" >&2; exit 1; }
case "$DEF_JSON_1" in
  *'"selection"'*) echo "FAIL: default --json must not contain selection" >&2; exit 1 ;;
esac

echo "=== [2/6] Overwrite protection & atomic snapshot persistence ==="
# Refuse pion.toml, source file, symlink alias, -o overlap, active CAS path.
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$WS/app_pkg/pion.toml" "$WS/app_pkg" >/dev/null 2>&1; then
  echo "FAIL: --write-reach must refuse pion.toml" >&2; exit 1
fi
ln -s "$WS/app_pkg/main.pion" "$TMP_DIR/src_alias.pion"
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$TMP_DIR/src_alias.pion" "$WS/app_pkg" >/dev/null 2>&1; then
  echo "FAIL: --write-reach must refuse source symlink alias" >&2; exit 1
fi
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --no-run -o "$TMP_DIR/out_bin" --write-reach "$TMP_DIR/out_bin" "$WS/app_pkg" >/dev/null 2>&1; then
  echo "FAIL: --write-reach must refuse -o overlap" >&2; exit 1
fi
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$CAS_DIR/snap.json" "$WS/app_pkg" >/dev/null 2>&1; then
  echo "FAIL: --write-reach must refuse path inside active CAS" >&2; exit 1
fi

# Write verified baseline snapshot.
SNAP="$TMP_DIR/reach-base.json"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$SNAP" "$WS" >/dev/null
python3 -SI - "$SNAP" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["format"] == "reach-snap-v2", d
assert d["hash_mode"] == "noline-v1", d
assert d["verified"] is True, d
assert len(d["packages"]) == 2, d
PY

# Failing run must leave existing snapshot byte-for-byte unchanged.
cp "$SNAP" "$TMP_DIR/snap_orig.json"
cat > "$WS/app_pkg/fail_tmp_test.pion" <<'EOF'
test "boom" {
  panic("boom")
}
EOF
if PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$SNAP" "$WS" >/dev/null 2>&1; then
  echo "FAIL: expected failing test run" >&2; exit 1
fi
cmp -s "$SNAP" "$TMP_DIR/snap_orig.json" || { echo "FAIL: failing run modified existing snapshot" >&2; exit 1; }
rm -f "$WS/app_pkg/fail_tmp_test.pion"

# Normal replacement of existing snapshot succeeds.
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$SNAP" "$WS" >/dev/null

echo "=== [3/6] 0-selected link skip, selective diff, --explain, --no-run, --filter & -p ==="
# Unchanged -> 0 selected, verify no test binary linked in fresh testbin/!
# First clear linked binaries (keep .o and .reach) to prove 0-selected skips linking!
for f in "$CAS_DIR/testbin/"*; do
  case "$f" in
    *.o|*.reach) ;;
    *) rm -f "$f" ;;
  esac
done
ZERO_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --explain --json "$WS")"
python3 -SI - "$ZERO_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
assert d["total"] == 0 and d["passed"] == 0 and d["failed"] == 0, d
sel = d["selection"]
assert sel["mode"] == "affected" and sel["rules"] == "affected-v2" and sel["hash_mode"] == "noline-v1", sel
assert len(sel["packages"]) == 2, sel
for p in sel["packages"]:
    assert p["fallback_reason"] is None and p["selected"] == 0 and p["skipped"] > 0, p
assert sel["why"] == [], sel
PY
LINKED_BINS="$(find "$CAS_DIR/testbin" -maxdepth 1 -type f ! -name '*.o' ! -name '*.reach' ! -name '*.tmp.*' | wc -l | tr -d ' ')"
[ "$LINKED_BINS" = "0" ] || { echo "FAIL: 0-selected linked $LINKED_BINS test binaries" >&2; exit 1; }

# --no-run --affected-from --json builds binaries and reports selected: [] + top-level selection.
NORUN_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --no-run --affected-from "$SNAP" --json "$WS")"
python3 -SI - "$NORUN_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["no_run"] is True, d
assert len(d["binaries"]) == 2, d
for b in d["binaries"]:
    assert b["selected"] == [], b
assert d["selection"]["mode"] == "affected", d
PY

# --filter "" matches all; non-empty non-matching --filter yields 0 candidates even on fallback.
FLT_EMPTY_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$TMP_DIR/missing.json" --filter "" --json "$WS/app_pkg")"
FLT_NONE_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$TMP_DIR/missing.json" --filter "no_such_test_xyz" --json "$WS/app_pkg")"
python3 -SI - "$FLT_EMPTY_JSON" "$FLT_NONE_JSON" <<'PY'
import json, sys
d1 = json.loads(sys.argv[1])
d2 = json.loads(sys.argv[2])
p1 = d1["selection"]["packages"][0]
p2 = d2["selection"]["packages"][0]
assert p1["fallback_reason"] == "baseline_missing" and p1["candidates"] == 2 and p1["selected"] == 2, p1
assert p2["fallback_reason"] == "baseline_missing" and p2["candidates"] == 0 and p2["selected"] == 0, p2
PY

# Edit dep_lib::add_one -> only dep_add and app_add selected (NOT app_mul!).
cat > "$WS/dep_lib/lib.pion" <<'EOF'
pub fn add_one(x : Int) -> Int {
  x + 2 - 1
}

pub fn mul_two(x : Int) -> Int {
  x * 2
}

test "dep_add" {
  if add_one(1) != 2 { panic("bad") }
}
EOF
CHG_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --explain --json "$WS")"
python3 -SI - "$CHG_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["passed"] == 2 and d["failed"] == 0, d
by_pkg = {p["package"]: p for p in d["selection"]["packages"]}
assert by_pkg["dep_lib"]["selected"] == 1 and by_pkg["dep_lib"]["reasons"]["changed"] == 1, by_pkg
assert by_pkg["app_pkg"]["selected"] == 1 and by_pkg["app_pkg"]["skipped"] == 1, by_pkg
why_names = sorted([(w["pkg"], w["name"], w["reason"]) for w in d["selection"]["why"]])
assert why_names == [("app_pkg", "app_add", "changed"), ("dep_lib", "dep_add", "changed")], why_names
PY

# -p single-package baseline -> workspace run triggers package_missing only for missing package.
SNAP_P="$TMP_DIR/snap_dep_only.json"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test -p dep_lib --write-reach "$SNAP_P" "$WS" >/dev/null
PMISS_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP_P" --json "$WS")"
python3 -SI - "$PMISS_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
by_pkg = {p["package"]: p for p in d["selection"]["packages"]}
assert by_pkg["dep_lib"]["fallback_reason"] is None and by_pkg["dep_lib"]["selected"] == 0, by_pkg
assert by_pkg["app_pkg"]["fallback_reason"] == "package_missing" and by_pkg["app_pkg"]["selected"] == 2, by_pkg
PY

# Unverified baseline (--no-run --write-reach) blocked unless --allow-unverified-baseline.
SNAP_UNV="$TMP_DIR/snap_unv.json"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --no-run --write-reach "$SNAP_UNV" "$WS" >/dev/null
UNV_BLK="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP_UNV" --json "$WS/dep_lib")"
UNV_OK="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP_UNV" --allow-unverified-baseline --json "$WS/dep_lib")"
python3 -SI - "$UNV_BLK" "$UNV_OK" <<'PY'
import json, sys
d1 = json.loads(sys.argv[1])
d2 = json.loads(sys.argv[2])
assert d1["selection"]["packages"][0]["fallback_reason"] == "baseline_unverified", d1
assert d2["selection"]["packages"][0]["fallback_reason"] is None and d2["selection"]["packages"][0]["selected"] == 0, d2
PY

echo "=== [4/6] Warm testmeta HIT with missing .reach rebuilds via SSA re-emit ONLY (zero QBE) ==="
# Refresh baseline & warm cache.
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$SNAP" "$WS" >/dev/null
# Delete all .reach sidecars while keeping .o and testmeta!
find "$CAS_DIR" -name '*.reach' -delete
# Run with PION_CAS_TRACE=1: must HIT both dep pkg .o and testmeta, rebuild .reach
# via SSA re-emit only (reason=reach_missing), and have ZERO CAS MISSes (zero QBE).
REBUILD_TRACE="$TMP_DIR/rebuild_trace.err"
REBUILD_JSON="$(PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --json "$WS" 2>"$REBUILD_TRACE")"
python3 -SI - "$REBUILD_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
for p in d["selection"]["packages"]:
    assert p["fallback_reason"] is None and p["selected"] == 0, p
PY
grep -q 'reason=reach_missing' "$REBUILD_TRACE" || { echo "FAIL: expected reach_missing in trace: $(cat "$REBUILD_TRACE")" >&2; exit 1; }
grep -q 'testmeta=app_pkg HIT' "$REBUILD_TRACE" || { echo "FAIL: expected testmeta HIT in trace: $(cat "$REBUILD_TRACE")" >&2; exit 1; }
if grep -q ' MISS ' "$REBUILD_TRACE"; then
  echo "FAIL: unexpected CAS MISS (QBE) during reach_missing rebuild: $(cat "$REBUILD_TRACE")" >&2; exit 1
fi

echo "=== [8/8] --always-filter union, priority, --filter / --write-reach & validation ==="
# CLI validation: strictly assert exit 1 and error output for all 4 negative forms.
AF_REQ_TXT_RC=0
AF_REQ_TXT="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --always-filter "app_mul" "$WS" 2>&1)" || AF_REQ_TXT_RC=$?
[ "$AF_REQ_TXT_RC" -eq 1 ] || { echo "FAIL: expected exit 1 for --always-filter without --affected-from (got $AF_REQ_TXT_RC): $AF_REQ_TXT" >&2; exit 1; }
case "$AF_REQ_TXT" in
  *"--always-filter requires --affected-from"*) ;;
  *) echo "FAIL: unexpected error text: $AF_REQ_TXT" >&2; exit 1 ;;
esac

AF_REQ_JSON_RC=0
AF_REQ_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --always-filter "app_mul" --json "$WS" 2>&1)" || AF_REQ_JSON_RC=$?
[ "$AF_REQ_JSON_RC" -eq 1 ] || { echo "FAIL: expected exit 1 for --always-filter --json without --affected-from (got $AF_REQ_JSON_RC): $AF_REQ_JSON" >&2; exit 1; }
python3 -SI - "$AF_REQ_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is False and "--always-filter requires --affected-from" in d["error"], d
PY

AF_VAL_MSG="--always-filter requires a value (use --always-filter=<substr> for values starting with '-')"
AF_MISS_VAL_RC=0
AF_MISS_VAL="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" "$WS" --always-filter 2>&1)" || AF_MISS_VAL_RC=$?
[ "$AF_MISS_VAL_RC" -eq 1 ] || { echo "FAIL: expected exit 1 for trailing --always-filter (got $AF_MISS_VAL_RC): $AF_MISS_VAL" >&2; exit 1; }
case "$AF_MISS_VAL" in
  *"$AF_VAL_MSG"*) ;;
  *) echo "FAIL: unexpected missing-value error: $AF_MISS_VAL" >&2; exit 1 ;;
esac

AF_SWALLOW_JSON_RC=0
AF_SWALLOW_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --always-filter --json "$WS" 2>&1)" || AF_SWALLOW_JSON_RC=$?
[ "$AF_SWALLOW_JSON_RC" -eq 1 ] || { echo "FAIL: expected exit 1 for --always-filter --json (got $AF_SWALLOW_JSON_RC): $AF_SWALLOW_JSON" >&2; exit 1; }
python3 -SI - "$AF_SWALLOW_JSON" "$AF_VAL_MSG" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is False and sys.argv[2] in d["error"], d
PY

AF_SWALLOW_NORUN_RC=0
AF_SWALLOW_NORUN="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --always-filter --no-run "$WS" 2>&1)" || AF_SWALLOW_NORUN_RC=$?
[ "$AF_SWALLOW_NORUN_RC" -eq 1 ] || { echo "FAIL: expected exit 1 for --always-filter --no-run (got $AF_SWALLOW_NORUN_RC): $AF_SWALLOW_NORUN" >&2; exit 1; }
case "$AF_SWALLOW_NORUN" in
  *"$AF_VAL_MSG"*) ;;
  *) echo "FAIL: unexpected swallow --no-run error: $AF_SWALLOW_NORUN" >&2; exit 1 ;;
esac

# Refresh verified baseline on current WS.
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$SNAP" "$WS" >/dev/null
# '=' form accepts values starting with '-' verbatim.
AF_DASH_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --always-filter=--json --explain --json "$WS")"
python3 -SI - "$AF_DASH_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["total"] == 0 and d["failed"] == 0, d
for p in d["selection"]["packages"]:
    assert p["reasons"]["always_filter"] == 0 and p["selected"] == 0, p
assert d["selection"]["why"] == [], d["selection"]
PY

# Without --always-filter, selection JSON must omit the key.
AF_OMIT_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --json "$WS")"
python3 -SI - "$AF_OMIT_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
for p in d["selection"]["packages"]:
    assert "always_filter" not in p["reasons"], p
PY

# Clear linked test binaries (keep .o and .reach) to prove 0-selected short-circuit is bypassed.
for f in "$CAS_DIR/testbin/"*; do
  case "$f" in
    *.o|*.reach) ;;
    *) rm -f "$f" ;;
  esac
done
AF_ONE_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --always-filter "app_mul" --explain --json "$WS")"
python3 -SI - "$AF_ONE_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["total"] == 1 and d["passed"] == 1 and d["failed"] == 0, d
by_pkg = {p["package"]: p for p in d["selection"]["packages"]}
assert by_pkg["dep_lib"]["selected"] == 0 and by_pkg["dep_lib"]["reasons"]["always_filter"] == 0, by_pkg
assert by_pkg["app_pkg"]["candidates"] == 2 and by_pkg["app_pkg"]["selected"] == 1 and by_pkg["app_pkg"]["skipped"] == 1, by_pkg
assert by_pkg["app_pkg"]["reasons"] == {"changed": 0, "added": 0, "fallback": 0, "always_filter": 1}, by_pkg
assert d["selection"]["why"] == [{"pkg": "app_pkg", "name": "app_mul", "reason": "always_filter"}], d["selection"]
PY
AF_LINKED_BINS="$(find "$CAS_DIR/testbin" -maxdepth 1 -type f ! -name '*.o' ! -name '*.reach' ! -name '*.tmp.*' | wc -l | tr -d ' ')"
[ "$AF_LINKED_BINS" -ge 1 ] || { echo "FAIL: expected linked test binary for --always-filter guard test" >&2; exit 1; }

# Repeatable --always-filter forms union, dedup, original order; compatible with --write-reach.
AF_SNAP_OUT="$TMP_DIR/af_out.json"
AF_MULTI_JSON="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --always-filter "app_mul" --always-filter="app_add" --always-filter "mul" --write-reach "$AF_SNAP_OUT" --explain --json "$WS")"
python3 -SI - "$AF_MULTI_JSON" "$AF_SNAP_OUT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["total"] == 2 and d["passed"] == 2 and d["failed"] == 0, d
assert [t["name"] for t in d["tests"]] == ["app_add", "app_mul"], d["tests"]
by_pkg = {p["package"]: p for p in d["selection"]["packages"]}
assert by_pkg["app_pkg"]["reasons"]["always_filter"] == 2 and by_pkg["app_pkg"]["skipped"] == 0, by_pkg
assert d["selection"]["why"] == [
    {"pkg": "app_pkg", "name": "app_add", "reason": "always_filter"},
    {"pkg": "app_pkg", "name": "app_mul", "reason": "always_filter"},
], d["selection"]
snap = json.load(open(sys.argv[2]))
assert snap["verified"] is True, snap
assert {p["package"]: len(p["tests"]) for p in snap["packages"]} == {"dep_lib": 1, "app_pkg": 2}, snap
PY

# --always-filter interacts strictly within post---filter candidates.
AF_FLT_MISS="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --filter "app_add" --always-filter "app_mul" --json "$WS/app_pkg")"
AF_FLT_HIT="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$SNAP" --filter "app_add" --always-filter "app_add" --explain --json "$WS/app_pkg")"
python3 -SI - "$AF_FLT_MISS" "$AF_FLT_HIT" <<'PY'
import json, sys
d1 = json.loads(sys.argv[1])
d2 = json.loads(sys.argv[2])
p1 = d1["selection"]["packages"][0]
p2 = d2["selection"]["packages"][0]
assert d1["total"] == 0 and p1["candidates"] == 1 and p1["selected"] == 0 and p1["skipped"] == 1 and p1["reasons"]["always_filter"] == 0, d1
assert d2["total"] == 1 and d2["passed"] == 1 and p2["candidates"] == 1 and p2["selected"] == 1 and p2["skipped"] == 0 and p2["reasons"]["always_filter"] == 1, d2
assert d2["selection"]["why"] == [{"pkg": "app_pkg", "name": "app_add", "reason": "always_filter"}], d2
PY

echo "=== [5/6] [test] build_bin = true negative (env_fp invalidation on binary source edit) ==="
CMDAPP="$TMP_DIR/cmdtest_app"
mkdir -p "$CMDAPP"
cat > "$CMDAPP/pion.toml" <<'EOF'
[package]
name = "build_bin_demo"
version = "0.1.0"

[test]
build_bin = true
EOF
cat > "$CMDAPP/main.pion" <<'EOF'
pub fn main(w : World) -> Int {
  io_println(w, "usage: demo v1")
  0
}
EOF
cat > "$CMDAPP/main_test.pion" <<'EOF'
test "build_bin_runs_binary" (w : World) {
  let bin = match env_get(w, "PION_TEST_BIN") {
    Some(p) => p
    None => panic("missing PION_TEST_BIN")
  }
  match proc_exec_capture(w, [bin]) {
    Ok(o) => {
      if o.trim() != "usage: demo v1" {
        panic("unexpected output: " + o)
      }
    }
    Err(e) => panic("built binary failed: " + e)
  }
}
EOF
CMD_SNAP="$TMP_DIR/cmd_snap.json"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --write-reach "$CMD_SNAP" "$CMDAPP" >/dev/null
# Mutate ONLY CLI output string in main.pion -> env_fp MUST change and fail the test.
python3 -SI - "$CMDAPP/main.pion" <<'PY'
import sys
p = sys.argv[1]
txt = open(p).read()
new_txt = txt.replace("usage: demo v1", "USAGE_CHANGED: demo v1", 1)
assert new_txt != txt, txt
open(p, "w").write(new_txt)
PY
CMD_RC=0
CMD_OUT="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" test --affected-from "$CMD_SNAP" --json "$CMDAPP")" || CMD_RC=$?
python3 -SI - "$CMD_OUT" "$CMD_RC" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert int(sys.argv[2]) != 0, (d, sys.argv[2])
assert d["ok"] is False and d["failed"] == 1, d
p = d["selection"]["packages"][0]
assert p["fallback_reason"] == "env_changed" and p["selected"] == 1, (p, sys.argv[2])
PY

echo "=== [12/12] Grouped >16-file package: --write-reach, --affected-from, #1855 pure consts, single-chunk .reach self-heal & monolith parity ==="
python3 -SI - "$PIONC" "$TMP_DIR/s12" <<'PY'
import json, os, shutil, subprocess, sys
from pathlib import Path

pionc = sys.argv[1]
wdir = Path(sys.argv[2])
wdir.mkdir(parents=True, exist_ok=True)
cas = wdir / "cas"
cas.mkdir()

def run_test(pkg_dir, *extra, trace=False, test_cache=False, check=True):
    env = dict(os.environ, PION_CACHE_DIR=str(cas))
    if trace:
        env["PION_CAS_TRACE"] = "1"
    else:
        env.pop("PION_CAS_TRACE", None)
    if test_cache:
        env.pop("PION_NO_TEST_CACHE", None)
    else:
        env["PION_NO_TEST_CACHE"] = "1"
    p = subprocess.run([pionc, "test", "--release", "--json", *extra, str(pkg_dir)], env=env, text=True, capture_output=True)
    if check and p.returncode != 0:
        raise AssertionError(f"cmd failed ({p.returncode}): {extra}\nstdout={p.stdout}\nstderr={p.stderr}")
    doc = json.loads(p.stdout)
    return p, doc

def write_grp_pkg(root: Path, h0_delta: int = 0, pure_extra: str = "", t2_extra: str = ""):
    root.mkdir(parents=True, exist_ok=True)
    (root / "pion.toml").write_text('[package]\nname = "grp_app"\nversion = "0.1.0"\n')
    for i in range(18):
        if i == 0:
            body = f"pub fn gh0(x : Int) -> Int {{ x + {h0_delta} }}\n{pure_extra}\n"
        elif i == 1:
            body = 'pub fn gh1(x : Int) -> Int { x + 1 }\ntest "gt_0" { assert(gh0(10) == 10, "0") }\n'
        elif i == 9:
            body = 'pub fn gh9(x : Int) -> Int { x + 9 }\ntest "gt_1" { assert(gh1(1) == 2, "1") }\n'
        elif i == 17:
            body = f'pub fn gh17(x : Int) -> Int {{ x + 17 }}\ntest "gt_2" {{ assert(gh17(1) == 18, "2"){t2_extra} }}\n'
        else:
            body = f"pub fn gh{i}(x : Int) -> Int {{ x + {i} }}\n"
        (root / f"g{i:02d}.pion").write_text(body)

def write_mono_pkg(root: Path, h0_delta: int = 0, pure_extra: str = "", t2_extra: str = ""):
    root.mkdir(parents=True, exist_ok=True)
    (root / "pion.toml").write_text('[package]\nname = "mono_app"\nversion = "0.1.0"\n')
    parts = [f"pub fn gh0(x : Int) -> Int {{ x + {h0_delta} }}", pure_extra,
             'pub fn gh1(x : Int) -> Int { x + 1 }',
             'pub fn gh17(x : Int) -> Int { x + 17 }',
             'test "gt_0" { assert(gh0(10) == 10, "0") }',
             'test "gt_1" { assert(gh1(1) == 2, "1") }',
             f'test "gt_2" {{ assert(gh17(1) == 18, "2"){t2_extra} }}']
    (root / "main.pion").write_text("\n".join(parts) + "\n")

grp = wdir / "grp_app"
mono = wdir / "mono_app"
base_pure = "pub let PURE_U : Array[Int] = [1, 2, 3]"
write_grp_pkg(grp, pure_extra=base_pure)
write_mono_pkg(mono, pure_extra=base_pure)

g_base = wdir / "g_base.json"
m_base = wdir / "m_base.json"
pg1, dg1 = run_test(grp, "--write-reach", str(g_base), trace=True, test_cache=True)
assert dg1["ok"] and dg1["total"] == 3 and dg1["passed"] == 3, dg1
assert dg1.get("reach_snapshot") == {"written": True}, dg1
assert list((cas / "obj").glob("*.objs")), "expected grouped .objs manifest"
assert list((cas / "ssa").glob("*.reach")), "expected grouped chunk ssa/*.reach"
assert not list((cas / "testbin").glob("*.reach")), "unexpected testbin/*.reach for grouped pkg"
run_test(mono, "--write-reach", str(m_base), test_cache=True)

# 12a: Warm no-op --affected-from selects 0 tests on both grouped & monolith
pg0, dg0 = run_test(grp, "--affected-from", str(g_base), "--explain", trace=True, test_cache=True)
pm0, dm0 = run_test(mono, "--affected-from", str(m_base), "--explain", test_cache=True)
assert dg0["selection"]["packages"][0]["selected"] == 0, dg0
assert dm0["selection"]["packages"][0]["selected"] == 0, dm0
assert "testmeta=grp_app HIT" in pg0.stderr, pg0.stderr
assert "REBUILD_REACH" not in pg0.stderr, pg0.stderr

# 12b: Delete ONE chunk ssa/*.reach -> zero-QBE self-heal via grp=1, NO fallback/MISS
reaches = sorted((cas / "ssa").glob("*.reach"))
assert len(reaches) >= 2, f"expected >=2 grouped chunk .reach files, got {reaches}"
reaches[0].unlink()
pg_heal, dg_heal = run_test(grp, "--write-reach", str(wdir / "g_heal.json"), trace=True, test_cache=True)
assert dg_heal["ok"] and dg_heal["total"] == 3, dg_heal
assert "testmeta=grp_app HIT" in pg_heal.stderr, pg_heal.stderr
assert "REBUILD_REACH reason=reach_missing grp=1" in pg_heal.stderr, pg_heal.stderr
assert "REBUILD_REACH_FALLBACK" not in pg_heal.stderr, pg_heal.stderr
assert "testmeta=grp_app MISS" not in pg_heal.stderr, pg_heal.stderr
assert reaches[0].is_file() and reaches[0].stat().st_size > 0, "evicted chunk .reach was not restored"

# 12c: Edit 1 test file -> matches monolith (selected == 1, gt_2 only), testres caches unchanged tests
write_grp_pkg(grp, pure_extra=base_pure, t2_extra="; assert(true, \"ok\")")
write_mono_pkg(mono, pure_extra=base_pure, t2_extra="; assert(true, \"ok\")")
pg_e, dg_e = run_test(grp, "--affected-from", str(g_base), "--explain", trace=True, test_cache=True)
pm_e, dm_e = run_test(mono, "--affected-from", str(m_base), "--explain", test_cache=True)
assert dg_e["selection"]["packages"][0]["selected"] == 1, dg_e
assert dm_e["selection"]["packages"][0]["selected"] == 1, dm_e
assert dg_e["selection"]["packages"][0]["selected"] == dm_e["selection"]["packages"][0]["selected"]
assert "hit=0" in pg_e.stderr or "testmeta=grp_app MISS" in pg_e.stderr, pg_e.stderr

# 12d: Edit detached pure runtime let (#1855) -> BOTH grouped and monolith pick 1 canary!
write_grp_pkg(grp, pure_extra="pub let PURE_U : Array[Int] = [1, 2, 3, 4]")
write_mono_pkg(mono, pure_extra="pub let PURE_U : Array[Int] = [1, 2, 3, 4]")
pg_p, dg_p = run_test(grp, "--affected-from", str(g_base), "--explain", trace=True, test_cache=True)
pm_p, dm_p = run_test(mono, "--affected-from", str(m_base), "--explain", test_cache=True)
gp = dg_p["selection"]["packages"][0]
mp = dm_p["selection"]["packages"][0]
assert gp["selected"] == 1 and gp["reasons"].get("canary") == 1, gp
assert mp["selected"] == 1 and mp["reasons"].get("canary") == 1, mp
assert "testres=grp_app hit=0" in pg_p.stderr, pg_p.stderr

# 12e: Unreferenced pure runtime let startup panic is caught by grouped canary
write_grp_pkg(grp, pure_extra='pub let PURE_U : Array[Int] = [1, 2, 3]\nlet BOOM : Int = { if gh0(1) == 1 { panic("grp boom") }\n 0 }')
pg_b, dg_b = run_test(grp, "--affected-from", str(g_base), "--explain", check=False, trace=True, test_cache=True)
assert pg_b.returncode != 0 and dg_b["failed"] >= 1, (pg_b.returncode, dg_b, pg_b.stderr)
assert dg_b["selection"]["packages"][0]["reasons"].get("canary") == 1, dg_b
PY

echo "=== [9/9] several --affected-from baselines: each vouches alone ==="
python3 -SI - "$PIONC" "$TMP_DIR" <<'PY'
import json, os, subprocess, sys
from pathlib import Path

pionc, tmp = Path(sys.argv[1]).resolve(), Path(sys.argv[2]) / "several"
root = tmp / "pkg"
root.mkdir(parents=True)
(root / "pion.toml").write_text('[package]\nname = "several"\nversion = "0.1.0"\n')
env = dict(os.environ, PION_CACHE_DIR=str(tmp / "cas"))

def source(a, b):
    (root / "lib.pion").write_text(
        f'fn a() -> Int {{ {a} }}\nfn b() -> Int {{ {b} }}\n'
        'test "a" { if a() < 0 { panic("bad a") } }\ntest "b" { if b() < 0 { panic("bad b") } }\n')

def run(*bases, args=(), rc=0):
    flags = [x for b in bases for x in ("--affected-from", b)]
    p = subprocess.run([pionc, "test", "--json", *flags, *args, root], cwd=tmp, env=env, capture_output=True, text=True)
    assert p.returncode == rc, (p.returncode, p.stdout, p.stderr)
    return json.loads(p.stdout), p.stderr

def ran(d):
    return [t["name"] for t in d["tests"]]

def edit(src, out, change):
    d = json.loads((tmp / src).read_text())
    change(d)
    (tmp / out).write_text(json.dumps(d))

source(1, 2)
run(args=("--write-reach", "old_b.json"))
source(3, 4)
run(args=("--write-reach", "old_a.json"))
source(3, 2)

# Each baseline knows one test as it is now.
assert ran(run("old_b.json")[0]) == ["a"] and ran(run("old_a.json")[0]) == ["b"]
for pair in (("old_a.json", "old_b.json"), ("old_b.json", "old_a.json")):
    d, err = run(*pair, args=("--write-reach", "now.json"))
    assert ran(d) == [] and d["selection"]["packages"][0]["skipped"] == 2 and "warning" not in err, (d, err)
    assert [b["path"] for b in d["selection"]["baselines"]] == list(pair) and d["selection"]["baseline"] == pair[0], d
assert json.loads((tmp / "now.json").read_text())["verified"] is True
assert ran(run("now.json")[0]) == []

# The environment of one baseline and the fingerprints of another never add up.
edit("now.json", "other_env.json", lambda d: d["packages"][0].update(env_fp="0" * 64))
def stale(d):
    for t in d["packages"][0]["tests"]:
        t["fp"] = "0" * 64
edit("now.json", "stale.json", stale)
for pair in (("other_env.json", "stale.json"), ("stale.json", "other_env.json")):
    d, _ = run(*pair)
    p = d["selection"]["packages"][0]
    assert ran(d) == ["a", "b"] and p["fallback_reason"] is None and p["reasons"]["changed"] == 2, d

# One name with two fingerprints: a match in either baseline is enough.
assert ran(run("stale.json", "now.json")[0]) == [] and ran(run("now.json", "stale.json")[0]) == []

# Unusable files are left out with a warning; when none is left, everything runs.
(tmp / "corrupt.json").write_text('{"format":"reach-snap-v2"')
edit("now.json", "format.json", lambda d: d.update(format="reach-snap-v0"))
edit("now.json", "unverified.json", lambda d: d.update(verified=False))
edit("now.json", "no_packages.json", lambda d: d.update(packages=[]))
(tmp / "empty.json").write_text("")
unusable = {"corrupt.json": "baseline_corrupt", "format.json": "baseline_corrupt", "unverified.json": "baseline_unverified",
            "empty.json": "baseline_missing", "absent.json": "baseline_missing"}
for name, why in unusable.items():
    d, err = run(name, "now.json")
    assert ran(d) == [] and d["selection"]["baselines"] == [{"path": name, "ignored": why}, {"path": "now.json", "ignored": None}], d
    assert f"warning: ignoring --affected-from baseline `{name}`: {why}" in err and "`now.json`" not in err, err
d, err = run(*unusable)
assert ran(d) == ["a", "b"] and err.count("warning: ignoring --affected-from") == len(unusable), (d, err)
assert ran(run("no_packages.json", "no_packages.json")[0]) == ["a", "b"]
assert ran(run("no_packages.json", "now.json")[0]) == []

# A skip that only an unverified baseline vouches for keeps the new snapshot unverified.
run("stale.json", "unverified.json", args=("--allow-unverified-baseline", "--write-reach", "out.json"))
assert json.loads((tmp / "out.json").read_text())["verified"] is False
run("now.json", "unverified.json", args=("--allow-unverified-baseline", "--write-reach", "out.json"))
assert json.loads((tmp / "out.json").read_text())["verified"] is True

# Rolling one of several baselines; a failed run leaves it as it was.
d, _ = run("old_a.json", "old_b.json", args=("--write-reach", "old_a.json"))
assert ran(d) == [] and json.loads((tmp / "old_a.json").read_text()) == json.loads((tmp / "now.json").read_text())
before = (tmp / "old_a.json").read_bytes()
source(-3, 2)
d, _ = run("old_a.json", "old_b.json", args=("--write-reach", "old_a.json"), rc=1)
assert ran(d) == ["a"] and d["failed"] == 1 and (tmp / "old_a.json").read_bytes() == before, d

# One baseline keeps its old output.
source(3, 2)
d, err = run("absent.json")
assert "baselines" not in d["selection"] and "warning" not in err, (d, err)
PY

}

group_d() {
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
echo "=== Rolling reach snapshots: single package and workspace ==="
python3 -SI - "$PIONC" "$TMP_DIR" <<'PY'
import json, os, subprocess, sys
from pathlib import Path

pionc, tmp = Path(sys.argv[1]).resolve(), Path(sys.argv[2])

def run(*args, base="snap.json", out="snap.json", fail=0):
    cmd = [pionc, "test", "--json", "--affected-from", base, "--write-reach", out, *args, root]
    p = subprocess.run(cmd, cwd=work, env=dict(os.environ, PION_CACHE_DIR=str(cache)),
                       capture_output=True, text=True)
    assert p.returncode == int(fail), (cmd, p.returncode, p.stdout, p.stderr)
    result = json.loads(p.stdout)
    if not fail:
        assert result["ok"] and result["selection"]["baseline"] == base, result
    return result

def package(name, text):
    path = root / name if workspace else root
    path.mkdir(parents=True)
    (path / "pion.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
    src = path / "lib.pion"
    src.write_text(text)
    return src

for workspace in (False, True):
    work = tmp / ("multi" if workspace else "single")
    root, cache, snap = work / "root", work / "cas", work / "snap.json"
    original = '''pub fn add(x : Int) -> Int { x + 1 }
test "first" { if add(1) != 2 { panic("bad") } }
test "second" { if add(2) != 3 { panic("bad") } }
test "stable" { if 1 != 1 { panic("bad") } }
'''
    src = package("alpha", original)
    sizes = {"alpha": 3}
    if workspace:
        (root / "pion.toml").write_text('[workspace]\nmembers = ["alpha", "beta", "empty_pkg"]\n')
        package("beta", 'test "beta" { if 2 != 2 { panic("bad") } }\n')
        package("empty_pkg", 'pub fn id(x : Int) -> Int { x }\n')
        sizes.update(beta=1, empty_pkg=0)
    cold = run()
    assert cold["passed"] == sum(sizes.values()), cold
    assert all(p["fallback_reason"] == "baseline_missing" for p in cold["selection"]["packages"]), cold
    first = json.loads(snap.read_bytes())
    assert first["verified"] and {p["package"]: len(p["tests"]) for p in first["packages"]} == sizes, first

    src.write_text(original.replace("x + 1", "x + 2 - 1"))
    warm = run("--explain")
    assert warm["passed"] == 2 and [w["name"] for w in warm["selection"]["why"]] == ["first", "second"], warm
    current = json.loads(snap.read_bytes())
    assert current["verified"] and current != first, current
    for f in (cache / "testbin").iterdir():
        if f.is_file() and f.suffix not in (".o", ".reach"):
            f.unlink()
    assert run()["total"] == 0
    assert not any(f.is_file() and f.suffix not in (".o", ".reach") for f in (cache / "testbin").iterdir())
    assert json.loads(snap.read_bytes()) == current

    # Both spellings must keep using the same updated file, including through a link.
    alias = work / "alias.json"
    alias.symlink_to("snap.json")
    src.write_text(original)
    assert run(base="./snap.json", out="alias.json")["passed"] == 2
    assert alias.is_symlink() and json.loads(snap.read_bytes()) == first
    assert run(base="alias.json", out="alias.json")["total"] == 0 and alias.is_symlink()

    saved = snap.read_bytes()
    src.write_text(original.replace("x + 1", "x + 9"))
    assert run(fail=True)["failed"] == 2 and snap.read_bytes() == saved
    src.write_text("pub fn broken(")
    run(fail=True)
    assert snap.read_bytes() == saved
    src.write_text(original)

    nr = run("--no-run", out="unverified.json")
    assert len(nr["binaries"]) == 1 + int(workspace) and all(b["selected"] == [] for b in nr["binaries"]), nr
    unv = work / "unverified.json"
    assert json.loads(unv.read_bytes()) == dict(first, verified=False)
    assert run("--allow-unverified-baseline", base=unv.name, out=unv.name)["total"] == 0
    assert not json.loads(unv.read_bytes())["verified"]
    src.write_text(original.replace("x + 1", "x + 2 - 1"))
    assert run("--allow-unverified-baseline", base=unv.name, out=unv.name)["passed"] == 2
    assert not json.loads(unv.read_bytes())["verified"]
    assert run(base=unv.name, out=unv.name)["passed"] == sum(sizes.values())
    assert json.loads(unv.read_bytes()) == current
    src.write_text(original)

    if workspace:
        stale = json.loads(saved)
        next(p for p in stale["packages"] if p["package"] == "beta")["env_fp"] = "0" * 64
        snap.write_text(json.dumps(stale))
        mixed = run()
        by_pkg = {p["package"]: p for p in mixed["selection"]["packages"]}
        assert by_pkg["beta"]["fallback_reason"] == "env_changed" and by_pkg["alpha"]["skipped"] == 3, mixed
        assert mixed["passed"] == 1 and json.loads(snap.read_bytes()) == first

    for path in (root, root / "pion.toml", src, cache / "bad.json"):
        assert "--write-reach" in run(out=path, fail=True)["error"]
    assert "--output" in run("--no-run", "-o", "snap.json", fail=True)["error"]
    assert "--filter" in run("--filter", "first", fail=True)["error"]
    assert snap.read_bytes() == saved

    dup = json.loads(saved)
    tests = next(p for p in dup["packages"] if p["package"] == "alpha")["tests"]
    tests.append(tests[0])
    snap.write_text(json.dumps(dup))
    # Duplicate names in the old snapshot force a full run of that package.
    # A clean current package can repair it, even in place.
    repaired = run()
    alpha = next(p for p in repaired["selection"]["packages"] if p["package"] == "alpha")
    assert alpha["fallback_reason"] == "dup_test_name" and alpha["selected"] == 3, repaired
    assert repaired["passed"] == 3 and snap.read_bytes() == saved
    assert run()["total"] == 0

    # Duplicate names in the current sources make the replacement ambiguous:
    # the tests pass, only the snapshot is refused.
    src.write_text(original.replace('test "second"', 'test "first"'))
    assert "dup_test_name" in run(fail=4)["reach_snapshot"]["error"]
    assert snap.read_bytes() == saved
PY

echo "=== Unwritten snapshots: full report, exit 4 only when tests and preparation passed ==="
python3 -SI - "$PIONC" "$TMP_DIR" <<'PY'
import json, os, subprocess, sys
from pathlib import Path

pionc, tmp = Path(sys.argv[1]).resolve(), Path(sys.argv[2]) / "unwritten"
cache, diag = tmp / "cas", tmp / "diag.json"
old = b'{"old":"snapshot"}\n'
tmp.mkdir()

def run(root, snap, *args, **env):
    diag.unlink(missing_ok=True)
    env = dict(os.environ, PION_CACHE_DIR=str(cache), PION_DIAG_TEST=str(diag), **env)
    return subprocess.run([pionc, "test", "--write-reach", snap, *args, root], cwd=tmp, env=env,
                          capture_output=True, text=True)

def package(path, name, text, head=""):
    path.mkdir(parents=True, exist_ok=True)
    (path / "pion.toml").write_text(f'{head}[package]\nname = "{name}"\nversion = "0.1.0"\n')
    (path / "lib.pion").write_text(text)

ok, bad = 'if 1 != 1 { panic("bad") }', 'panic("expected failure")'

# No fingerprints: two tests of one package share a name.
def fingerprint(root, last):
    package(root, "fp", f'test "same" {{ {ok} }}\ntest "same" {{ {ok} }}\ntest "last" {{ {last} }}\n')

# Duplicate package ids: a hybrid root named like its member's directory gives
# both the id `dup`, renamed `#<i>:dup`; the other members already have those.
def duplicate(root, last):
    names = ["dup", "#0:dup", "#1:dup", "#2:dup", "#3:dup"]
    package(root, "dup", f'test "root" {{ {ok} }}\n', f"[workspace]\nmembers = {json.dumps(names)}\n\n")
    for i, name in enumerate(names):
        package(root / name, f"m{i}", f'test "m{i}" {{ {last if i == 0 else ok} }}\n')

# The destination becomes a directory while the tests run (no permission bits:
# root ignores them). The old snapshot is moved next to it.
def blocked(root, last):
    snap = json.dumps(str(tmp / "blocked.snap"))
    package(root, "blocked", f"""test "block" (w : World) {{
  if fs_exists(w, {snap}) && !fs_is_dir(w, {snap}) {{
    if !fs_rename(w, {snap}, {snap} + ".moved") || !fs_mkdir_p(w, {snap}) {{
      panic("cannot replace the snapshot with a directory")
    }}
  }}
}}
test "last" {{ {last} }}
""")

def check_kept(snap):
    if snap.is_dir():
        assert not list(snap.iterdir()), list(snap.iterdir())
        snap.rmdir()
        Path(f"{snap}.moved").rename(snap)
    assert snap.read_bytes() == old, snap
    assert not [p for p in tmp.iterdir() if ".tmp" in p.name], list(tmp.iterdir())

# (fixture, its tests in report order, the one that fails in the failing run, reason)
for make, tests, last_test, why in [
    (fingerprint, [("fp", "same"), ("fp", "same"), ("fp", "last")], ("fp", "last"), "dup_test_name"),
    (duplicate, [("dup", "root")] + [(f"m{i}", f"m{i}") for i in (1, 2, 3, 4, 0)], ("m0", "m0"),
     "duplicate or empty stable_id"),
    (blocked, [("blocked", "block"), ("blocked", "last")], ("blocked", "last"), "is a directory"),
]:
    total = len(tests)
    root, snap = tmp / make.__name__, tmp / (make.__name__ + ".snap")
    snap.write_bytes(old)
    for last, rc in ((ok, 4), (bad, 1)):
        make(root, last)
        failed = int(rc == 1)
        p = run(root, snap, "--json", "--timings", PION_CAS_TRACE="1")
        d = json.loads(p.stdout)
        ctx = (make.__name__, p.returncode, d, p.stderr)
        assert p.returncode == rc and d["ok"] is False and "error" not in d, ctx
        assert (d["total"], d["passed"], d["failed"]) == (total, total - failed, failed), ctx
        assert [(t["pkg"], t["name"], t["ok"]) for t in d["tests"]] == [
            (*t, not (failed and t == last_test)) for t in tests], ctx
        assert "timings" in d, ctx
        assert d["reach_snapshot"]["written"] is False, ctx
        assert ("tests failed" if failed else why) in d["reach_snapshot"]["error"], ctx
        assert "[test] load=" in p.stderr and "total_ms" in json.loads(diag.read_bytes()), ctx
        check_kept(snap)

        p = run(root, snap)
        ctx = (make.__name__, p.returncode, p.stdout, p.stderr)
        assert p.returncode == rc and f"{total - failed} passed; {failed} failed" in p.stdout, ctx
        errors = [l for l in p.stderr.splitlines() if l.startswith("error:")]
        assert len(errors) == 1 and ("tests failed" if failed else why) in errors[0], ctx
        assert diag.exists(), ctx
        check_kept(snap)

# The checks accept a destination whose directory does not exist; the write fails.
root, missing = tmp / "fingerprint", tmp / "missing"
package(root, "fp", f'test "a" {{ {ok} }}\ntest "b" {{ {ok} }}\n')
p = run(root, "missing/target", "--json")
d = json.loads(p.stdout)
assert p.returncode == 4 and d["ok"] is False and (d["total"], d["passed"], d["failed"]) == (2, 2, 0), (p.returncode, d)
assert [(t["name"], t["ok"]) for t in d["tests"]] == [("a", True), ("b", True)], d
assert d["reach_snapshot"] == {"written": False, "error": "failed to write reach snapshot: missing/target"}, d
assert not missing.exists() and not [p for p in tmp.iterdir() if ".tmp" in p.name], list(tmp.iterdir())

# --no-run still lists every binary it built.
root, snap = tmp / "fingerprint", tmp / "fingerprint.snap"
fingerprint(root, ok)
p = run(root, snap, "--no-run", "--json")
d = json.loads(p.stdout)
assert p.returncode == 4 and d["ok"] is False and d["no_run"] is True, (p.returncode, d)
assert [b["tests"] for b in d["binaries"]] == [["same", "same", "last"]] and diag.exists(), d
assert all(os.path.isfile(b["binary"]) and os.access(b["binary"], os.X_OK) for b in d["binaries"]), d
assert d["reach_snapshot"]["written"] is False and "dup_test_name" in d["reach_snapshot"]["error"], d
check_kept(snap)
p = run(root, snap, "--no-run")
assert p.returncode == 4 and p.stdout and p.stderr.count("error:") == 1, (p.returncode, p.stdout, p.stderr)
check_kept(snap)

package(root, "fp", f'test "only" {{ {ok} }}\n')
for args in ((), ("--no-run",)):
    p = run(root, snap, "--json", *args)
    d = json.loads(p.stdout)
    assert p.returncode == 0 and d["ok"] is True and d["reach_snapshot"] == {"written": True}, (p.returncode, d)
    assert json.loads(snap.read_bytes())["verified"] is (not args), args
    snap.write_bytes(old)
p = subprocess.run([pionc, "test", "--json", root], env=dict(os.environ, PION_CACHE_DIR=str(cache)),
                   capture_output=True, text=True)
assert p.returncode == 0 and "reach_snapshot" not in json.loads(p.stdout), (p.returncode, p.stdout)

# A run that ends before its tests, on a compile error or a refused path, exits 1.
for text, dest, field in (('test "only" { 1 + "a" }\n', snap, "diagnostics"),
                          (f'test "only" {{ {ok} }}\n', root / "lib.pion", "error")):
    package(root, "fp", text)
    before = dest.read_bytes()
    p = run(root, dest, "--json")
    d = json.loads(p.stdout)
    assert p.returncode == 1 and d["ok"] is False and field in d, (p.returncode, d)
    assert d["reach_snapshot"]["written"] is False and d["reach_snapshot"]["error"], d
    assert dest.read_bytes() == before
PY

echo "=== [10/10] a test that passed only in its isolated rerun is not in the snapshot ==="
python3 -SI - "$PIONC" "$TMP_DIR" <<'PY'
import json, os, subprocess, sys
from pathlib import Path

pionc, tmp = Path(sys.argv[1]).resolve(), Path(sys.argv[2]) / "rerun"
tmp.mkdir()
env = dict(os.environ, PION_CACHE_DIR=str(tmp / "cas"))
(tmp / "pion.toml").write_text('[workspace]\nmembers = ["mixed", "clean"]\n')
for name in ("mixed", "clean"):
    (tmp / name).mkdir()
    (tmp / name / "pion.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
(tmp / "clean" / "lib.pion").write_text('test "other" { assert(1 + 1 == 2, "sum") }\n')
# `needs_clean` fails after `leaves_dirt` in one process and passes alone.
def mixed(limit):
    (tmp / "mixed" / "lib.pion").write_text(
        'let SEEN : AtomicInt = AtomicInt::new(0)\n'
        'test "leaves_dirt" { let _ = SEEN.fetch_add(1) }\n'
        'test "needs_clean" { if SEEN.load() > %s { panic("dirt") } }\n'
        'test "plain" { assert(1 + 1 == 2, "sum") }\n' % limit)

def run(*bases, out=None, args=(), reruns=0):
    flags = [x for b in bases for x in ("--affected-from", b)] + (["--write-reach", out] if out else [])
    p = subprocess.run([pionc, "test", "--json", *flags, *args, tmp], cwd=tmp, env=env, capture_output=True, text=True)
    d = json.loads(p.stdout)
    assert p.returncode == 0 and d.get("isolated_reruns", 0) == reruns, (p.returncode, d, p.stderr)
    return sorted(t["name"] for t in d["tests"]), d

def snap(name):
    d = json.loads((tmp / name).read_text())
    assert d["verified"] is True, d
    return sorted(t["name"] for p in d["packages"] for t in p["tests"])

ALL, KEPT = ["leaves_dirt", "needs_clean", "other", "plain"], ["leaves_dirt", "other", "plain"]
mixed("0")
names, d = run(out="base.json", reruns=1)
assert names == ALL and d["reach_snapshot"] == {"written": True} and snap("base.json") == KEPT, (d, snap("base.json"))

# It runs again, as an added test of a package the baseline knows; the others are skipped.
for bases in (("base.json",), ("base.json", "base.json")):
    names, d = run(*bases)
    p = [p for p in d["selection"]["packages"] if p["package"] == "mixed"][0]
    assert names == ["needs_clean"] and p["fallback_reason"] is None and p["reasons"] == {"changed": 0, "added": 1, "fallback": 0}, d

# One file as baseline and snapshot: left out while the pass needs a rerun, back after a clean one.
assert run("base.json", out="base.json", args=("--always-filter", ""), reruns=1)[0] == ALL and snap("base.json") == KEPT
assert run("base.json", out="base.json")[0] == ["needs_clean"] and snap("base.json") == ALL
assert run("base.json")[0] == []

# With several baselines each one still vouches alone: a clean pass in another one counts, but only for the same code.
run(out="dirty.json", reruns=1)
assert snap("dirty.json") == KEPT and run("dirty.json", "base.json")[0] == []
mixed("SEEN.load() / 1000")
run(out="dirty.json", reruns=1)
for bases in (("dirty.json", "base.json"), ("base.json", "dirty.json")):
    assert run(*bases)[0] == ["needs_clean"], bases
PY

echo "=== Section 11: per-const pure-init detachment, canary, chunk shift, fail-closed, and testres anti-miss ==="
python3 -SI - "$PIONC" "$TMP_DIR" <<'PY'
import json, os, shutil, subprocess, sys
from pathlib import Path

pionc, root_tmp = sys.argv[1], Path(sys.argv[2])
wdir = root_tmp / "pure_const_detach"
if wdir.exists():
    shutil.rmtree(wdir)
cas = wdir / "cas"
ws = wdir / "ws"
(ws / "dep").mkdir(parents=True)
(ws / "app").mkdir(parents=True)
(ws / "pion.toml").write_text('[workspace]\nmembers = ["dep", "app"]\n')
(ws / "dep" / "pion.toml").write_text('[package]\nname = "dep"\nversion = "0.1.0"\n')
(ws / "app" / "pion.toml").write_text('[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ndep = { path = "../dep" }\n')

env = dict(os.environ, PION_CACHE_DIR=str(cas))

def run_test(pkg_path, *args, check=True, trace=False, test_cache=False):
    e = dict(env)
    if trace:
        e["PION_CAS_TRACE"] = "1"
    if test_cache:
        e.pop("PION_NO_TEST_CACHE", None)
    p = subprocess.run([pionc, "test", "--json", *args, str(pkg_path)], cwd=ws, env=e, capture_output=True, text=True)
    if check and p.returncode != 0:
        raise AssertionError(f"rc={p.returncode}\nstdout={p.stdout}\nstderr={p.stderr}")
    return p, json.loads(p.stdout)

# 1 & 2: Unused Mutex::new(0) canary + chained pure A -> B propagation (no pion_rc_freeze)
(ws / "dep" / "lib.pion").write_text(
    'pub fn id_int(x : Int) -> Int { x }\n'
    'pub let B : Int = id_int(1)\n'
    'pub let A : Mutex[Int] = Mutex::new(B)\n'
    'pub let C : Map[String, Int] = Map::new()\n'
    'pub fn val_c() -> Int { C.length() }\n'
)
(ws / "app" / "app_test.pion").write_text(
    'import "dep"\n'
    'test "uses_a" { assert(dep::A.with_lock(fn(v) { v }) >= 1, "a") }\n'
    'test "uses_c" { assert(dep::val_c() == 0, "c") }\n'
    'test "uses_none" { assert(1 + 1 == 2, "none") }\n'
)
base1 = wdir / "base1.json"
run_test(ws / "app", "--write-reach", str(base1))

# 1a: Add unused Mutex::new(0) -> exactly 1 canary selected, 2 skipped
(ws / "dep" / "lib.pion").write_text(
    'pub let UNUSED_MU : Mutex[Int] = Mutex::new(0)\n'
    'pub fn id_int(x : Int) -> Int { x }\n'
    'pub let B : Int = id_int(1)\n'
    'pub let A : Mutex[Int] = Mutex::new(B)\n'
    'pub let C : Map[String, Int] = Map::new()\n'
    'pub fn val_c() -> Int { C.length() }\n'
)
_, d1a = run_test(ws / "app", "--affected-from", str(base1), "--explain")
p1a = d1a["selection"]["packages"][0]
assert p1a["fallback_reason"] is None and p1a["selected"] == 1 and p1a["skipped"] == 2, p1a
assert p1a["reasons"] == {"changed": 0, "added": 0, "fallback": 0, "canary": 1}, p1a
assert d1a["selection"]["why"] == [{"pkg": "app", "name": "uses_a", "reason": "canary"}], d1a["selection"]

# 1b: Unused Mutex::new(0) + edit val_c -> only uses_c runs, canary == 0
(ws / "dep" / "lib.pion").write_text(
    'pub let UNUSED_MU : Mutex[Int] = Mutex::new(0)\n'
    'pub fn id_int(x : Int) -> Int { x }\n'
    'pub let B : Int = id_int(1)\n'
    'pub let A : Mutex[Int] = Mutex::new(B)\n'
    'pub let C : Map[String, Int] = Map::new()\n'
    'pub fn val_c() -> Int { C.length() + 0 }\n'
)
_, d1b = run_test(ws / "app", "--affected-from", str(base1), "--explain")
p1b = d1b["selection"]["packages"][0]
assert p1b["selected"] == 1 and p1b["reasons"] == {"changed": 1, "added": 0, "fallback": 0}, p1b
assert [w["name"] for w in d1b["selection"]["why"]] == ["uses_c"], d1b["selection"]

# 2: Modify B -> only uses_a (via A -> B chain) selected
(ws / "dep" / "lib.pion").write_text(
    'pub fn id_int(x : Int) -> Int { x }\n'
    'pub let B : Int = id_int(2)\n'
    'pub let A : Mutex[Int] = Mutex::new(B)\n'
    'pub let C : Map[String, Int] = Map::new()\n'
    'pub fn val_c() -> Int { C.length() }\n'
)
_, d2 = run_test(ws / "app", "--affected-from", str(base1), "--explain")
p2 = d2["selection"]["packages"][0]
assert p2["selected"] == 1 and p2["reasons"] == {"changed": 1, "added": 0, "fallback": 0}, p2
assert [w["name"] for w in d2["selection"]["why"]] == ["uses_a"], d2["selection"]

# 3: Crossing init_chunk_* boundary (>16 pure runtime consts) -> no chunk-shift cascade
chunk_lines = [f"pub let K{i:02d} : Mutex[Int] = Mutex::new({i})" for i in range(18)]
(ws / "dep" / "lib.pion").write_text("\n".join(chunk_lines) + "\n")
(ws / "app" / "app_test.pion").write_text(
    'import "dep"\n'
    'test "uses_k00" { assert(dep::K00.with_lock(fn(v) { v }) == 0, "k00") }\n'
    'test "uses_k17" { assert(dep::K17.with_lock(fn(v) { v }) == 17, "k17") }\n'
)
base3 = wdir / "base3.json"
run_test(ws / "app", "--write-reach", str(base3))
(ws / "dep" / "lib.pion").write_text("pub let NEW_FIRST : Mutex[Int] = Mutex::new(99)\n" + "\n".join(chunk_lines) + "\n")
_, d3 = run_test(ws / "app", "--affected-from", str(base3), "--explain")
p3 = d3["selection"]["packages"][0]
assert p3["selected"] == 1 and p3["skipped"] == 1 and p3["reasons"].get("canary") == 1, p3

# 4: Impure (clock/extern), cross-global write, and #thread_local stay fail-closed in init_order_fp
(ws / "dep" / "lib.pion").write_text(
    'pub let BASE_ARR : Array[Int] = [1, 2, 3]\n'
    'pub let SAFE_VAL : Int = 10\n'
)
(ws / "app" / "app_test.pion").write_text(
    'import "dep"\n'
    'test "t_one" { assert(1 == 1, "1") }\n'
    'test "t_two" { assert(2 == 2, "2") }\n'
    'test "t_three" { assert(3 == 3, "3") }\n'
)
base4 = wdir / "base4.json"
run_test(ws / "app", "--write-reach", str(base4))

# 4a: cross-global write
(ws / "dep" / "lib.pion").write_text(
    'pub let BASE_ARR : Array[Int] = [1, 2, 3]\n'
    'pub let SAFE_VAL : Int = 10\n'
    'let MUT_OTHER : Int = { BASE_ARR.push(4); 1 }\n'
)
_, d4a = run_test(ws / "app", "--affected-from", str(base4), "--explain")
p4a = d4a["selection"]["packages"][0]
assert p4a["selected"] == 3 and p4a["reasons"]["changed"] == 3 and "canary" not in p4a["reasons"], p4a

# 4b: impure clock/extern call
(ws / "dep" / "lib.pion").write_text(
    'extern "C" fn getpid() -> Int\n'
    'pub let BASE_ARR : Array[Int] = [1, 2, 3]\n'
    'pub let SAFE_VAL : Int = 10\n'
    'let IMP_PID : Int = unsafe { getpid() }\n'
)
_, d4b = run_test(ws / "app", "--affected-from", str(base4), "--explain")
p4b = d4b["selection"]["packages"][0]
assert p4b["selected"] == 3 and p4b["reasons"]["changed"] == 3 and "canary" not in p4b["reasons"], p4b

# 4c: #thread_local access in runtime let
(ws / "dep" / "lib.pion").write_text(
    'pub let BASE_ARR : Array[Int] = [1, 2, 3]\n'
    'pub let SAFE_VAL : Int = 10\n'
    '#thread_local\n'
    'let TL_BOX : Array[Int] = [7]\n'
    'let READS_TL : Int = TL_BOX.length()\n'
)
_, d4c = run_test(ws / "app", "--affected-from", str(base4), "--explain")
p4c = d4c["selection"]["packages"][0]
assert p4c["selected"] == 3 and p4c["reasons"]["changed"] == 3 and "canary" not in p4c["reasons"], p4c

# 4d: pion_rc_freeze on a non-fresh global handle fails closed in init_order_fp
(ws / "dep" / "lib.pion").write_text(
    'pub let BASE_ARR : Array[Int] = [1, 2, 3]\n'
    'pub let SAFE_VAL : Int = 10\n'
    'let REF_A : AtomicInt = AtomicInt::new(1)\n'
    'let MU_REF : Mutex[AtomicInt] = Mutex::new(REF_A)\n'
)
_, d4d = run_test(ws / "app", "--affected-from", str(base4), "--explain")
p4d = d4d["selection"]["packages"][0]
assert p4d["selected"] == 3 and p4d["reasons"]["changed"] == 3 and "canary" not in p4d["reasons"], p4d

# 5: Startup panic / div-by-zero / OOB in unreferenced pure let + testres anti-miss!
(ws / "dep" / "lib.pion").write_text(
    'pub fn id_int(x : Int) -> Int { x }\n'
    'pub let PURE_UNUSED : Array[Int] = [1, 2, 3]\n'
)
(ws / "app" / "app_test.pion").write_text(
    'import "dep"\n'
    'test "t_first" { assert(dep::id_int(1) == 1, "1") }\n'
    'test "t_second" { assert(dep::id_int(2) == 2, "2") }\n'
)
base5 = wdir / "base5.json"
p5w, _ = run_test(ws / "app", "--write-reach", str(base5), trace=True, test_cache=True)
# Confirm warm testres cache hit before mutating pure unused const.
p5h, _ = run_test(ws / "app", "--filter", "t_second", trace=True, test_cache=True)
assert "testres=app hit=1" in p5h.stderr, p5h.stderr

panic_cases = [
    ("panic", 'let BOOM : Int = { if id_int(1) == 1 { panic("init boom") }\n 0 }\n', True),
    # AArch64 `sdiv` returns 0 on divide-by-zero (traps on x86_64/Wasm32); verify canary/filter execute without stale testres hit.
    ("div0", 'fn z() -> Int { id_int(0) }\nlet BOOM : Int = 10 / z()\n', False),
    ("oob", 'let BOOM : Int = { let xs : Array[Int] = [1, 2]\n xs[id_int(5)] }\n', True),
]
for label, snippet, must_fail in panic_cases:
    (ws / "dep" / "lib.pion").write_text('pub fn id_int(x : Int) -> Int { x }\npub let PURE_UNUSED : Array[Int] = [1, 2, 3]\n' + snippet)
    pa, da = run_test(ws / "app", "--affected-from", str(base5), "--explain", check=False, trace=True, test_cache=True)
    if must_fail:
        assert pa.returncode != 0 and da["failed"] >= 1, (label, pa.returncode, da, pa.stderr)
    p5a = da["selection"]["packages"][0]
    assert p5a["selected"] == 1 and p5a["reasons"].get("canary") == 1, (label, p5a)
    assert "testres=app hit=0" in pa.stderr, (label, pa.stderr)

    pf, df = run_test(ws / "app", "--filter", "t_second", check=False, trace=True, test_cache=True)
    if must_fail:
        assert pf.returncode != 0 and df["failed"] >= 1, (label, pf.returncode, df, pf.stderr)
    assert "testres=app hit=0" in pf.stderr, (label, pf.stderr)

# 6: Legacy reach-snap-v1 baseline fails closed (baseline_corrupt)
(ws / "dep" / "lib.pion").write_text('pub fn id_int(x : Int) -> Int { x }\npub let PURE_UNUSED : Array[Int] = [1, 2, 3]\n')
old_snap = wdir / "old_v1.json"
old_snap.write_text(json.dumps({
    "format": "reach-snap-v1",
    "hash_mode": "noline-v1",
    "verified": True,
    "packages": [{"package": "app", "stable_id": "app", "env_fp": "0" * 64, "tests": []}],
}))
_, d6 = run_test(ws / "app", "--affected-from", str(old_snap))
p6 = d6["selection"]["packages"][0]
assert p6["fallback_reason"] == "baseline_corrupt" and p6["selected"] == p6["candidates"], p6
PY

}

run_groups group_d group_b group_c group_a
echo "PASS: p_reach_affected_tests (all 12 sections)"
