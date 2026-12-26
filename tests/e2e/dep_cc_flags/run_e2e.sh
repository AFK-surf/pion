#!/bin/sh
# `[link.dep.<pkg>]` / `[link.dep.<pkg>.<os>]` / `[link.dep.<pkg>.<target>]`:
# a consumer passes `cc_flags` to the `c_sources` of a package it depends on.
#   1. `dep` bundles a provider (`amalg.c`, compiled out under
#      `-DPION_DEP_EXTERNAL`); `app_default` uses it (prints 1), `app_ext`
#      turns it off from its own manifest and links its own (prints 42), and
#      `app_trans -> mid -> dep` does the same transitively (prints 63: its
#      host-target section adds 1, its other-target section must not apply).
#      Common + `<os>` + `<target>` sections, a relative `-Iinc` resolved
#      against the consumer's directory.
#   2. One shared PION_CACHE_DIR, builds alternated: no CAS cross-talk (each
#      output stays), warm rebuilds hit every `c_source`.
#   3. Editing the consumer's `-I` header misses exactly the `c_source` that
#      includes it and changes the output; restoring it hits again.
#   4. `pionc test -p <member>` from the workspace root: each member's tests
#      see their own flags; `app_ext`'s never reach `app_default`'s run, and
#      `-p app_ext` compiles only its own variant of `dep` (no plain one).
#   5. `[dev-dependencies]` edges count only for the package under test:
#      `mid_dev` dev-depends on `dep` with `[link.dep.dep]` (its tests see 11),
#      `app_dd` depends on `mid_dev` and `dep` (its tests and build see 1).
#   6. One `pionc test` of the whole workspace: every member's tests pass in
#      the same run; warm, every slot hits.
#   7. A flag holding a newline never shares a CAS entry with two flags.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  */*) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL (dep_cc_flags): $*" >&2
  exit 1
}

echo "=== E2E: [link.dep.<pkg>] cc_flags for a dependency's c_sources ==="

case "$(uname -s)" in
  Darwin) OS=macos ;;
  MINGW* | MSYS* | CYGWIN*) OS=windows ;;
  *) OS=linux ;;
esac
# The default target: `pionc --version` prints `pionc <v> (<target>, ...)`.
HOST="$("$PIONC" --version | sed -n 's/^pionc [^(]*(\([a-z0-9_]*\),.*/\1/p' | head -n 1)"
[ -n "$HOST" ] || fail "could not read the host target from pionc --version"
# A target that is never the host one.
if [ "$HOST" = amd64_win ]; then OTHER=android_arm64; else OTHER=amd64_win; fi

WS="$TMP_DIR/ws"
mkdir -p "$WS/dep/src" "$WS/dep/csrc" "$WS/mid/src" \
  "$WS/app_default/src" "$WS/app_ext/src" "$WS/app_ext/csrc" "$WS/app_ext/inc" \
  "$WS/app_trans/src" "$WS/app_trans/csrc" "$WS/app_trans/inc" \
  "$WS/mid_dev/src" "$WS/app_dd/src" "$WS/app_nl_a/src" "$WS/app_nl_b/src"

# app_nl_* are not members: standalone packages beside the workspace (7).
wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["dep", "mid", "app_default", "app_ext", "app_trans", "mid_dev", "app_dd"]
EOF

wf > "$WS/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"

[link]
c_sources = ["csrc/dep.c", "csrc/amalg.c"]
EOF
# dep.c: the scale a consumer's header may set (-Iinc -DPION_DEP_HDR) plus
# what its target sections add.
wf > "$WS/dep/csrc/dep.c" <<'EOF'
#include <stdint.h>
#if defined(PION_DEP_HDR)
#include "dep_cfg.h"
#endif
#ifndef DEP_CFG_SCALE
#define DEP_CFG_SCALE 1
#endif
#ifndef DEP_TARGET_ADD
#define DEP_TARGET_ADD 0
#endif
#ifndef DEP_OTHER_ADD
#define DEP_OTHER_ADD 0
#endif
int64_t dep_scale(void) { return (int64_t)DEP_CFG_SCALE + DEP_TARGET_ADD + DEP_OTHER_ADD; }
EOF
# amalg.c mirrors a bundled amalgamation a host can compile out.
wf > "$WS/dep/csrc/amalg.c" <<'EOF'
#include <stdint.h>
#if !defined(PION_DEP_EXTERNAL)
int64_t dep_provider(void) { return 1; }
#endif
EOF
wf > "$WS/dep/src/lib.pion" <<'EOF'
extern "C" fn dep_provider() -> Int64
extern "C" fn dep_scale() -> Int64
pub fn value() -> Int64 { unsafe { dep_provider() } * unsafe { dep_scale() } }
EOF
wf > "$WS/dep/src/dep_test.pion" <<'EOF'
test "dep_own_provider" { debug_assert(value() == 1L, "dep's own tests use its bundled provider") }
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
pub fn mid_value() -> Int64 { dep::value() }
EOF

wf > "$WS/app_default/pion.toml" <<'EOF'
[package]
name = "app_default"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
wf > "$WS/app_default/src/main.pion" <<'EOF'
import "dep"
pub fn got() -> Int64 { dep::value() }
fn main(world : World) -> Unit { io_println(world, got().to_string()) }
EOF
wf > "$WS/app_default/src/app_default_test.pion" <<'EOF'
test "default_provider" { debug_assert(got() == 1L, "app_default sees the bundled provider") }
EOF

wf > "$WS/app_ext/pion.toml" <<EOF
[package]
name = "app_ext"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }

[link]
c_sources = ["csrc/host_provider.c"]

[link.dep.dep]
cc_flags = ["-Iinc"]

[link.dep.dep.$OS]
cc_flag = "-DPION_DEP_EXTERNAL"

[link.dep.dep]
cc_flags = ["-DPION_DEP_HDR"]
EOF
wf > "$WS/app_ext/csrc/host_provider.c" <<'EOF'
#include <stdint.h>
int64_t dep_provider(void) { return 42; }
EOF
wf > "$WS/app_ext/inc/dep_cfg.h" <<'EOF'
#define DEP_CFG_SCALE 1
EOF
wf > "$WS/app_ext/src/main.pion" <<'EOF'
import "dep"
pub fn got() -> Int64 { dep::value() }
fn main(world : World) -> Unit { io_println(world, got().to_string()) }
EOF
wf > "$WS/app_ext/src/app_ext_test.pion" <<'EOF'
test "ext_provider" { debug_assert(got() == 42L, "app_ext links its own provider") }
EOF

# app_trans -> mid -> dep: 21 * (2 from its header + 1 from its host-target
# section) = 63; its section for another target would add 100.
wf > "$WS/app_trans/pion.toml" <<EOF
[package]
name = "app_trans"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }

[link]
c_sources = ["csrc/host_provider.c"]

[link.dep.dep]
cc_flags = ["-DPION_DEP_EXTERNAL", "-Iinc", "-DPION_DEP_HDR"]

[link.dep.dep.$HOST]
cc_flags = ["-DDEP_TARGET_ADD=1"]

[link.dep.dep.$OTHER]
cc_flags = ["-DDEP_OTHER_ADD=100"]
EOF
wf > "$WS/app_trans/csrc/host_provider.c" <<'EOF'
#include <stdint.h>
int64_t dep_provider(void) { return 21; }
EOF
wf > "$WS/app_trans/inc/dep_cfg.h" <<'EOF'
#define DEP_CFG_SCALE 2
EOF
wf > "$WS/app_trans/src/main.pion" <<'EOF'
import "mid"
pub fn got() -> Int64 { mid::mid_value() }
fn main(world : World) -> Unit { io_println(world, got().to_string()) }
EOF
wf > "$WS/app_trans/src/app_trans_test.pion" <<'EOF'
test "trans_provider" { debug_assert(got() == 63L, "app_trans links its own provider and host-target flags") }
EOF

# mid_dev reaches dep only through [dev-dependencies].
wf > "$WS/mid_dev/pion.toml" <<'EOF'
[package]
name = "mid_dev"
version = "0.1.0"

[dev-dependencies]
dep = { path = "../dep" }

[link.dep.dep]
cc_flags = ["-DDEP_TARGET_ADD=10"]
EOF
wf > "$WS/mid_dev/src/lib.pion" <<'EOF'
pub fn mid_dev_marker() -> Int64 { 7L }
EOF
wf > "$WS/mid_dev/src/mid_dev_test.pion" <<'EOF'
import "dep"
test "mid_dev_dev_edge" { debug_assert(dep::value() == 11L, "mid_dev's own dev edge applies its [link.dep.dep]") }
EOF
wf > "$WS/app_dd/pion.toml" <<'EOF'
[package]
name = "app_dd"
version = "0.1.0"

[dependencies]
mid_dev = { path = "../mid_dev" }
dep = { path = "../dep" }
EOF
wf > "$WS/app_dd/src/main.pion" <<'EOF'
import "dep"
import "mid_dev"
pub fn got() -> Int64 { dep::value() * (mid_dev::mid_dev_marker() / 7L) }
fn main(world : World) -> Unit { io_println(world, got().to_string()) }
EOF
wf > "$WS/app_dd/src/app_dd_test.pion" <<'EOF'
test "dd_no_dev_leak" { debug_assert(got() == 1L, "mid_dev's dev edge never reaches app_dd") }
EOF

# Two standalone consumers whose flags join to the same text with "\n".
for v in a b; do
  if [ "$v" = a ]; then
    FL='"-DDEP_A=1", "-DDEP_TARGET_ADD=10"'
  else
    FL='"-DDEP_A=1\n-DDEP_TARGET_ADD=10"'
  fi
  wf > "$WS/app_nl_$v/pion.toml" <<EOF
[package]
name = "app_nl_$v"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }

[link.dep.dep]
cc_flags = [$FL]
EOF
  wf > "$WS/app_nl_$v/src/main.pion" <<'EOF'
import "dep"
fn main(world : World) -> Unit { io_println(world, dep::value().to_string()) }
EOF
done

CAS="$TMP_DIR/cas"
mkdir -p "$CAS"

# build <app> <tag> [cache dir]: builds with a CAS trace in $TMP_DIR/<tag>.trace.
build() {
  PION_CACHE_DIR="${3:-$CAS}" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/$2.bin" "$WS/$1" \
    > "$TMP_DIR/$2.out" 2> "$TMP_DIR/$2.trace" || {
      cat "$TMP_DIR/$2.out" "$TMP_DIR/$2.trace" >&2
      fail "build $1 ($2)"
    }
}
expect_out() {
  got="$("$TMP_DIR/$1.bin")"
  [ "$got" = "$2" ] || fail "$1: expected output $2, got '$got'"
}
# cstub_count <trace file> <HIT|MISS> [path pattern]
cstub_count() {
  grep -c "^\[cas\] cstub=${3:-.*} $2 " "$1" || true
}
expect_cstub() {
  _n="$(cstub_count "$TMP_DIR/$1.trace" "$2")"
  [ "$_n" = "$3" ] || fail "$1: expected $3 cstub $2, got $_n: $(grep '^\[cas\] cstub=' "$TMP_DIR/$1.trace" || true)"
}

# 1 + 2. Alternate cold / warm builds on one CAS.
build app_default d1
expect_out d1 1
build app_ext e1
expect_out e1 42
build app_trans t1
expect_out t1 63
build app_default d2
expect_out d2 1
build app_ext e2
expect_out e2 42
build app_trans t2
expect_out t2 63
expect_cstub d2 MISS 0
expect_cstub e2 MISS 0
expect_cstub t2 MISS 0
expect_cstub d2 HIT 2
expect_cstub e2 HIT 3
expect_cstub t2 HIT 3
# app_ext compiled dep's sources under its own keys: cold, both missed.
[ "$(cstub_count "$TMP_DIR/e1.trace" MISS '.*/dep/csrc/.*')" = 2 ] ||
  fail "e1: dep's c_sources should miss under app_ext's flags"
echo "(1-2) app_default=1 app_ext=42 app_trans=63 (host target section on, other off) alternated on one CAS, warm 100% cstub HIT -> OK"

# 3. The consumer's -I header is a dependency of dep.c's object.
wf > "$WS/app_ext/inc/dep_cfg.h" <<'EOF'
#define DEP_CFG_SCALE 2
EOF
build app_ext e3
expect_out e3 84
[ "$(cstub_count "$TMP_DIR/e3.trace" MISS '.*/dep/csrc/dep.c')" = 1 ] || fail "e3: dep.c should miss after its header changed"
expect_cstub e3 MISS 1
expect_cstub e3 HIT 2
build app_default d3
expect_out d3 1
expect_cstub d3 MISS 0
expect_cstub d3 HIT 2
# Back to the first header: the first object is still in the CAS.
wf > "$WS/app_ext/inc/dep_cfg.h" <<'EOF'
#define DEP_CFG_SCALE 1
EOF
build app_ext e4
expect_out e4 42
expect_cstub e4 MISS 0
expect_cstub e4 HIT 3
echo "(3) consumer -I header edit -> exactly dep.c MISS (84), app_default untouched, restore -> HIT (42) -> OK"

# run_test <tag> <expected total> <cache dir> [-p <member>]: pionc test from
# the workspace root, with a CAS trace in $TMP_DIR/<tag>.trace.
run_test() {
  _tag="$1"
  _total="$2"
  _cas="$3"
  shift 3
  PION_CACHE_DIR="$_cas" PION_CAS_TRACE=1 "$PIONC" test --json "$@" "$WS" \
    > "$TMP_DIR/$_tag.json" 2> "$TMP_DIR/$_tag.trace" || {
      cat "$TMP_DIR/$_tag.json" "$TMP_DIR/$_tag.trace" >&2
      fail "pionc test $* ($_tag)"
    }
  python3 -S - "$TMP_DIR/$_tag.json" "$_total" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
n = int(sys.argv[2])
assert d["ok"] is True and d["total"] == n and d["passed"] == n and d["failed"] == 0, d
PYEOF
}

# 4. One member at a time.
run_test p_default 1 "$CAS" -p app_default
run_test p_ext 1 "$CAS" -p app_ext
run_test p_default2 1 "$CAS" -p app_default
expect_cstub p_default2 MISS 0
expect_cstub p_default2 HIT 2
CAS_EXT="$TMP_DIR/cas_ext"
mkdir -p "$CAS_EXT"
run_test p_ext_cold 1 "$CAS_EXT" -p app_ext
n_dep="$(cstub_count "$TMP_DIR/p_ext_cold.trace" MISS '.*/dep/csrc/.*')"
[ "$n_dep" = 2 ] || fail "cold pionc test -p app_ext compiled $n_dep dep objects (want 2: its variant of dep.c and amalg.c only)"
echo "(4) pionc test -p app_default (bundled) / -p app_ext (host, only its variant compiled), no leak -> OK"

# 5. Dev edges count only for the package under test.
run_test p_mid_dev 1 "$CAS" -p mid_dev
run_test p_app_dd 1 "$CAS" -p app_dd
build app_dd dd1
expect_out dd1 1
echo "(5) mid_dev's dev edge applies to its own tests (11), never to app_dd's tests or build (1) -> OK"

# 6. The whole workspace in one run, cold and warm. Slots: dep's own objects
# (2), app_ext's and app_trans's own (1 + 1), and the variants of dep for
# app_ext, app_trans and mid_dev (3 x 2).
CAS_ALL="$TMP_DIR/cas_all"
mkdir -p "$CAS_ALL"
run_test all_cold 6 "$CAS_ALL"
expect_cstub all_cold MISS 10
run_test all_warm 6 "$CAS_ALL"
expect_cstub all_warm MISS 0
expect_cstub all_warm HIT 10
echo "(6) pionc test of the whole workspace: dep=1 app_default=1 app_ext=42 app_trans=63 mid_dev=11 app_dd=1 in one run, cold 10 MISS, warm 10 HIT -> OK"

# 7. ["-DDEP_A=1", "-DDEP_TARGET_ADD=10"] warms the CAS; the single flag
# "-DDEP_A=1\n-DDEP_TARGET_ADD=10" must not hit its objects (whatever the C
# compiler then makes of a newline in a -D).
CAS_NL="$TMP_DIR/cas_nl"
mkdir -p "$CAS_NL"
build app_nl_a nla "$CAS_NL"
expect_out nla 11
PION_CACHE_DIR="$CAS_NL" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/nlb.bin" "$WS/app_nl_b" \
  > "$TMP_DIR/nlb.out" 2> "$TMP_DIR/nlb.trace" && nlb_rc=0 || nlb_rc=$?
[ "$(cstub_count "$TMP_DIR/nlb.trace" HIT '.*/dep/csrc/dep.c')" = 0 ] ||
  fail "a newline flag hit the object of two flags: $(grep '^\[cas\] cstub=' "$TMP_DIR/nlb.trace")"
[ "$(cstub_count "$TMP_DIR/nlb.trace" MISS '.*/dep/csrc/dep.c')" = 1 ] || fail "nlb: dep.c should miss (build rc=$nlb_rc)"
echo "(7) [\"-DDEP_A=1\\n-DDEP_TARGET_ADD=10\"] never hits [\"-DDEP_A=1\", \"-DDEP_TARGET_ADD=10\"] (build rc=$nlb_rc) -> OK"

# 8. Ordering invariance: an unrelated `dev_deps` edge (`ord_a` -> `ord_b`)
# must never reverse `[link.dep.ord_c]` overrides across `build`, `test -p`,
# `test --deps`, and workspace `test`; the tested root's own `dev_deps` still
# apply with the tested root overriding last.
WS_ORD="$TMP_DIR/ws_ord"
CAS_ORD="$TMP_DIR/cas_ord"
mkdir -p "$WS_ORD/ord_c/src" "$WS_ORD/ord_c/csrc" \
  "$WS_ORD/ord_a/src" "$WS_ORD/ord_b/src" \
  "$WS_ORD/ord_root/src" "$WS_ORD/ord_root_dev/src" "$CAS_ORD"

wf > "$WS_ORD/pion.toml" <<'EOF'
[workspace]
members = ["ord_c", "ord_a", "ord_b", "ord_root", "ord_root_dev"]
EOF

wf > "$WS_ORD/ord_c/pion.toml" <<'EOF'
[package]
name = "ord_c"
version = "0.1.0"

[link]
c_sources = ["csrc/val.c"]
EOF
wf > "$WS_ORD/ord_c/csrc/val.c" <<'EOF'
#include <stdint.h>
#ifndef VAL
#define VAL 0
#endif
#ifdef __OPTIMIZE__
#define OPT_FLAG 100
#else
#define OPT_FLAG 0
#endif
int64_t ord_val(void) { return (int64_t)(VAL + OPT_FLAG); }
EOF
wf > "$WS_ORD/ord_c/src/lib.pion" <<'EOF'
extern "C" fn ord_val() -> Int64
pub fn value() -> Int64 { unsafe { ord_val() } }
EOF

wf > "$WS_ORD/ord_a/pion.toml" <<'EOF'
[package]
name = "ord_a"
version = "0.1.0"

[dependencies]
ord_c = { path = "../ord_c" }

[dev-dependencies]
ord_b = { path = "../ord_b" }

[link.dep.ord_c]
cc_flags = ["-O0", "-DVAL=1"]
EOF
wf > "$WS_ORD/ord_a/src/lib.pion" <<'EOF'
import "ord_c"
pub fn a_val() -> Int64 { ord_c::value() }
EOF
wf > "$WS_ORD/ord_a/src/ord_a_test.pion" <<'EOF'
import "ord_b"
test "ord_a_dev_override" {
  let _ = ord_b::b_val()
  debug_assert(a_val() == 1L, "ord_a overrides its dev_dep ord_b")
}
EOF

wf > "$WS_ORD/ord_b/pion.toml" <<'EOF'
[package]
name = "ord_b"
version = "0.1.0"

[dependencies]
ord_c = { path = "../ord_c" }

[link.dep.ord_c]
cc_flags = ["-O2", "-DVAL=2"]
EOF
wf > "$WS_ORD/ord_b/src/lib.pion" <<'EOF'
import "ord_c"
pub fn b_val() -> Int64 { ord_c::value() }
EOF

wf > "$WS_ORD/ord_root/pion.toml" <<'EOF'
[package]
name = "ord_root"
version = "0.1.0"

[dependencies]
ord_a = { path = "../ord_a" }
ord_b = { path = "../ord_b" }
EOF
wf > "$WS_ORD/ord_root/src/main.pion" <<'EOF'
import "ord_a"
import "ord_b"
pub fn got() -> Int64 { ord_a::a_val() }
fn main(world : World) -> Unit {
  let _ = ord_b::b_val()
  io_println(world, got().to_string())
}
EOF
wf > "$WS_ORD/ord_root/src/ord_root_test.pion" <<'EOF'
test "ord_root_matches_build" {
  debug_assert(got() == 102L, "ord_a (-O0, VAL=1) then ord_b (-O2, VAL=2) must yield 102")
}
EOF

wf > "$WS_ORD/ord_root_dev/pion.toml" <<'EOF'
[package]
name = "ord_root_dev"
version = "0.1.0"

[dependencies]
ord_a = { path = "../ord_a" }

[dev-dependencies]
ord_b = { path = "../ord_b" }

[link.dep.ord_c]
cc_flags = ["-DVAL=9"]
EOF
wf > "$WS_ORD/ord_root_dev/src/main.pion" <<'EOF'
import "ord_a"
pub fn got() -> Int64 { ord_a::a_val() }
fn main(world : World) -> Unit { io_println(world, got().to_string()) }
EOF
wf > "$WS_ORD/ord_root_dev/src/ord_root_dev_test.pion" <<'EOF'
import "ord_b"
test "ord_root_dev_last" {
  let _ = ord_b::b_val()
  debug_assert(got() == 109L, "ord_a then dev_dep ord_b (-O2) then root (-DVAL=9) must yield 109")
}
EOF

ord_key() {
  sed -n 's|^\[cas\] cstub=.*/ord_c/csrc/val\.c [A-Z]* key=\([0-9a-f]*\).*|\1|p' "$1" | head -n 1
}
ord_run_test() {
  _tag="$1"
  _total="$2"
  _target="$3"
  shift 3
  PION_CACHE_DIR="$CAS_ORD" PION_CAS_TRACE=1 "$PIONC" test --json "$@" "$_target" \
    > "$TMP_DIR/$_tag.json" 2> "$TMP_DIR/$_tag.trace" || {
      cat "$TMP_DIR/$_tag.json" "$TMP_DIR/$_tag.trace" >&2
      fail "pionc test $* $_target ($_tag)"
    }
  python3 -S - "$TMP_DIR/$_tag.json" "$_total" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
n = int(sys.argv[2])
assert d["ok"] is True and d["total"] == n and d["passed"] == n and d["failed"] == 0, d
PYEOF
}

PION_CACHE_DIR="$CAS_ORD" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/ord_root.bin" "$WS_ORD/ord_root" \
  > "$TMP_DIR/ord_b.out" 2> "$TMP_DIR/ord_b.trace" || {
    cat "$TMP_DIR/ord_b.out" "$TMP_DIR/ord_b.trace" >&2
    fail "build ord_root"
  }
expect_out ord_root 102
k_build="$(ord_key "$TMP_DIR/ord_b.trace")"
[ -n "$k_build" ] || fail "missing ord_c cstub key for build ord_root"

PION_CACHE_DIR="$CAS_ORD" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/ord_root_dev.bin" "$WS_ORD/ord_root_dev" \
  > "$TMP_DIR/ord_bd.out" 2> "$TMP_DIR/ord_bd.trace" || {
    cat "$TMP_DIR/ord_bd.out" "$TMP_DIR/ord_bd.trace" >&2
    fail "build ord_root_dev"
  }
expect_out ord_root_dev 9

ord_run_test ord_tp 1 "$WS_ORD" -p ord_root
k_test_p="$(ord_key "$TMP_DIR/ord_tp.trace")"
[ "$k_test_p" = "$k_build" ] || fail "ord_root build key $k_build != test -p key $k_test_p"
grep -q 'ord_c/csrc/val\.c HIT key='"$k_build" "$TMP_DIR/ord_tp.trace" ||
  fail "ord_root test -p did not HIT build CAS key $k_build"

ord_run_test ord_td 2 "$WS_ORD/ord_root" --deps
grep -q 'ord_c/csrc/val\.c HIT key='"$k_build" "$TMP_DIR/ord_td.trace" ||
  fail "ord_root test --deps did not HIT build CAS key $k_build"

ord_run_test ord_ws 3 "$WS_ORD"
grep -q 'ord_c/csrc/val\.c HIT key='"$k_build" "$TMP_DIR/ord_ws.trace" ||
  fail "workspace test did not HIT build CAS key $k_build"
echo "(8) unrelated dev_deps never flips [link.dep.*] order across build/test -p/test --deps/test (key=$k_build, ord_root=102, ord_a=1, ord_root_dev build=9 test=109) -> OK"

# 9. Canonical test closure link order: an unrelated `dev_deps` edge
# (`left` -> `right`) must never flip weak-symbol link order or the `testbin`
# CAS key across `build`, `test app`, `test -p app`, `test --deps app`, and
# workspace `test`.
WS_LINK="$TMP_DIR/ws_link"
CAS_LINK="$TMP_DIR/cas_link"
mkdir -p "$WS_LINK/base/src" "$WS_LINK/left/src" "$WS_LINK/right/src" "$WS_LINK/app/src" "$CAS_LINK"
wf > "$WS_LINK/pion.toml" <<'EOF'
[workspace]
members = ["left", "right", "app", "base"]
EOF
wf > "$WS_LINK/base/pion.toml" <<'EOF'
[package]
name = "base"
version = "0.1.0"

[link]
c_sources = ["base.c"]
EOF
wf > "$WS_LINK/base/base.c" <<'EOF'
#include <stdint.h>
extern int64_t weak_marker(void);
#ifndef EXTRA
#define EXTRA 0
#endif
int64_t get_marker(void) { return weak_marker() + EXTRA; }
EOF
wf > "$WS_LINK/base/src/lib.pion" <<'EOF'
extern "C" fn get_marker() -> Int64
pub fn value() -> Int64 { unsafe { get_marker() } }
EOF
wf > "$WS_LINK/left/pion.toml" <<'EOF'
[package]
name = "left"
version = "0.1.0"

[dependencies]
base = { path = "../base" }

[dev-dependencies]
right = { path = "../right" }

[link]
c_sources = ["left.c"]
EOF
wf > "$WS_LINK/left/left.c" <<'EOF'
#include <stdint.h>
__attribute__((weak,noinline)) int64_t weak_marker(void) { return 11; }
EOF
wf > "$WS_LINK/left/src/lib.pion" <<'EOF'
import "base"
pub fn value() -> Int64 { base::value() }
EOF
wf > "$WS_LINK/right/pion.toml" <<'EOF'
[package]
name = "right"
version = "0.1.0"

[dependencies]
base = { path = "../base" }

[link]
c_sources = ["right.c"]
EOF
wf > "$WS_LINK/right/right.c" <<'EOF'
#include <stdint.h>
__attribute__((weak,noinline)) int64_t weak_marker(void) { return 22; }
EOF
wf > "$WS_LINK/right/src/lib.pion" <<'EOF'
import "base"
pub fn value() -> Int64 { base::value() }
EOF
wf > "$WS_LINK/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
left = { path = "../left" }
right = { path = "../right" }

[link.dep.base]
cc_flags = ["-DEXTRA=1000"]
EOF
wf > "$WS_LINK/app/src/main.pion" <<'EOF'
import "right"
import "left"
pub fn value() -> Int64 { left::value() }
fn main(world : World) -> Unit { io_println(world, value().to_string()) }
EOF
wf > "$WS_LINK/app/src/app_test.pion" <<'EOF'
test "expect_build" { debug_assert(value() == 1011L, "actual " + value().to_string()) }
EOF
PION_CACHE_DIR="$CAS_LINK" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/link_app.bin" "$WS_LINK/app" \
  > "$TMP_DIR/link_b.out" 2> "$TMP_DIR/link_b.trace" || {
    cat "$TMP_DIR/link_b.out" "$TMP_DIR/link_b.trace" >&2
    fail "build ws_link/app"
  }
[ "$("$TMP_DIR/link_app.bin")" = "1011" ] || fail "build ws_link/app printed $("$TMP_DIR/link_app.bin"), want 1011"
link_run_test() {
  _tag="$1"
  shift
  PION_CACHE_DIR="$CAS_LINK" PION_CAS_TRACE=1 PION_NO_TEST_CACHE=1 "$PIONC" test --json --jobs 1 "$@" \
    > "$TMP_DIR/$_tag.json" 2> "$TMP_DIR/$_tag.trace" || {
      cat "$TMP_DIR/$_tag.json" "$TMP_DIR/$_tag.trace" >&2
      fail "ws_link test $* ($_tag)"
    }
  python3 -S - "$TMP_DIR/$_tag.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["total"] == 1 and d["passed"] == 1 and d["failed"] == 0, d
PYEOF
  sed -n 's|^\[cas\] test=app [A-Z]* bin=\([0-9a-f]*\).*|\1|p' "$TMP_DIR/$_tag.trace" | head -n 1
}
lk_plain="$(link_run_test lk_plain "$WS_LINK/app")"
lk_p="$(link_run_test lk_p -p app "$WS_LINK")"
lk_deps="$(link_run_test lk_deps --deps "$WS_LINK/app")"
lk_ws="$(link_run_test lk_ws "$WS_LINK")"
[ -n "$lk_plain" ] || fail "missing test=app bin key for plain ws_link test"
[ "$lk_p" = "$lk_plain" ] || fail "ws_link test -p bin key $lk_p != plain $lk_plain"
[ "$lk_deps" = "$lk_plain" ] || fail "ws_link test --deps bin key $lk_deps != plain $lk_plain"
[ "$lk_ws" = "$lk_plain" ] || fail "ws_link workspace test bin key $lk_ws != plain $lk_plain"
echo "(9) unrelated dev_deps never flips closure link order or testbin key across build/test/test -p/test --deps/workspace test (bin=$lk_plain, result=1011) -> OK"

echo "PASS (dep_cc_flags)"
