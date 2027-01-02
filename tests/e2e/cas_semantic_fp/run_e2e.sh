#!/bin/sh
# CAS keys follow the compiler's semantic identity, not how the host C toolchain
# linked it (SPEC.md §6 "Compiler Fingerprint"):
#   B  the same compiler and QBE sources in other images (pionc build-id flipped,
#      qbe padded): every front key (check, native packages and units, Wasm32)
#      hits A's entries; executables (image-bound) relink; same outputs.
#   C  a different compiler (pion_cli_link_id changed): every front key misses.
#   Q  a different QBE source id: native package/unit keys miss; check and
#      Wasm32 (no QBE) hit.
#   R  a different libpionrt.a only: front keys (testmeta included) hit;
#      executables and test binaries relink.
#   12 the same sources really relinked with another linker option (other bytes,
#      other build-id): front equal, host differs; a workspace with a git
#      dependency and tests hits every front key, executables and test binaries
#      relink (a toolchain cache rebuilt by another recipe must not go cold).
#   PION_QBE as a bare name resolves in PATH once (another QBE there misses);
#   an unreadable qbe fails closed (E_CACHE_FP); a new libpionrt_simd.a alone
#   relinks executables and test binaries and the test sees it.
# Linux ELF hosts only (patching a Mach-O / PE image breaks its signature or
# checksum); the gate pionc there must carry a semantic id.
# Usage: sh tests/e2e/cas_semantic_fp/run_e2e.sh <pionc>
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PATCH="python3 -S $HERE/patch.py"

fail() {
  echo "FAIL (cas_semantic_fp): $*" >&2
  exit 1
}

if [ "$(uname -s)" != "Linux" ]; then
  echo "SKIP: cas_semantic_fp patches ELF images (Linux only)"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
SELF_PID=""
NDK_PID=""
PROF_PID=""
WOPT_PID=""
C_PID=""
Q_PID=""
cleanup_cas_sem() {
  for _p in "$C_PID" "$Q_PID" "$NDK_PID" "$PROF_PID" "$SELF_PID" "$WOPT_PID"; do
    [ -n "$_p" ] || continue
    kill "$_p" >/dev/null 2>&1 || true
    wait "$_p" >/dev/null 2>&1 || true
  done
  rm -rf "$TMP_DIR"
}
trap cleanup_cas_sem EXIT
cas_copy_tree() {
  rm -rf "$2"
  cp -R --reflink=auto "$1" "$2" 2>/dev/null && return 0
  rm -rf "$2"
  cp -R "$1" "$2"
}
T="$TMP_DIR/tc"
mkdir -p "$T"
export PION_CACHE_DIR="$TMP_DIR/cas"
e2e_seed_ccver "$PION_CACHE_DIR"

"$PIONC" doctor --json > "$T/doctor.json"
eval "$(python3 -S - "$T/doctor.json" <<'PY'
import json, shlex, sys
doc = json.load(open(sys.argv[1]))
cf = doc.get("cache_fp", {})
vals = {
    "MODE": cf.get("mode", ""),
    "DIRECT_OBJ": cf.get("direct_obj", ""),
    "FRONT_A": cf.get("front", ""),
    "HOST_A": cf.get("host", ""),
    "IMG_REASON": cf.get("image_reason", ""),
    "QBE": doc["qbe"]["path"],
    "RT": doc["rt_lib"]["path"],
    "SEMID": cf.get("pionc_semid", ""),
    "QSRC": cf.get("qbe_src_id", ""),
    "IMG_A": cf.get("pionc_image", ""),
}
for k, v in vals.items():
    print(f"{k}={shlex.quote(str(v))}")
PY
)"
if [ "$MODE" = "image" ] && [ "$DIRECT_OBJ" = "False" ]; then
  # RV64 (and PION_NO_DIRECT_OBJ=1): objects come from the host assembler, so
  # every key stays image-bound by design.
  [ "$FRONT_A" = "$HOST_A" ] ||
    fail "external-assembler target: front differs from host"
  echo "PASS: cas_semantic_fp (external assembler: image-bound keys, front == host)"
  exit 0
fi
[ "$MODE" = "semantic" ] ||
  fail "gate pionc keys its cache on its image: $IMG_REASON"
LINK_ID="$(printf '%s' "$SEMID" | cut -d: -f2)"
OTHER_ID="$(printf '%s' "$LINK_ID" | tr '0123456789abcdef' '123456789abcdef0')"
[ "${#LINK_ID}" -eq 64 ] || fail "unexpected pionc_semid '$SEMID'"

# (12) below needs a cold build of the compiler in its own CAS: start it now, beside
# the checks before it (it shares nothing with them), and wait for it in (12).
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
CLI_RT="$(dirname -- "$RT")/libpionrt_cli.a"
SELF_OK=0
if [ -f "$CLI_RT" ] && [ -d "$ROOT_DIR/compiler/src/cli" ] && command -v cc >/dev/null 2>&1; then
  SELF_OK=1
  (
    cd "$ROOT_DIR"
    e2e_seed_ccver "$TMP_DIR/cas_self"
    PION_QBE="$QBE" PION_RT_LIB="$CLI_RT" PION_CACHE_DIR="$TMP_DIR/cas_self" \
      "$PIONC" build -o "$T/pionc_k" compiler/src/core compiler/src/cli
  ) > "$TMP_DIR/self_k.log" 2>&1 &
  SELF_PID=$!
fi

$PATCH buildid "$PIONC" "$T/pionc_b"
$PATCH pad "$QBE" "$T/qbe_b"
$PATCH hex "$PIONC" "$T/pionc_c" "$LINK_ID" "$OTHER_ID"
$PATCH qbeid "$QBE" "$T/qbe_q" "$OTHER_ID"
$PATCH armember "$RT" "$T/rt_r.a"
chmod +x "$T/pionc_b" "$T/qbe_b" "$T/pionc_c" "$T/qbe_q"
for S in simd; do
  [ -f "$(dirname -- "$RT")/libpionrt_$S.a" ] && cp "$(dirname -- "$RT")/libpionrt_$S.a" "$T/libpionrt_$S.a"
done
# rt_r.a resolves its libpionrt_simd.a next to itself, like the gate's.
cp "$T/rt_r.a" "$T/libpionrt.a"

# B's doctor: same front fingerprint, another image-bound one.
PION_QBE="$T/qbe_b" PION_RT_LIB="$RT" "$T/pionc_b" doctor --json > "$T/doctor_b.json"
eval "$(python3 -S - "$T/doctor_b.json" <<'PY'
import json, shlex, sys
cf = json.load(open(sys.argv[1])).get("cache_fp", {})
for envk, field in [("FRONT_B", "front"), ("HOST_B", "host"), ("IMG_B", "pionc_image")]:
    print(f"{envk}={shlex.quote(str(cf.get(field, '')))}")
PY
)"
[ "$FRONT_B" = "$FRONT_A" ] || fail "B front fingerprint differs from A"
[ "$HOST_B" != "$HOST_A" ] || fail "B host fingerprint equals A"
[ "$IMG_B" != "$IMG_A" ] ||
  fail "B pionc image id equals A"

WS="$TMP_DIR/ws"
mkdir -p "$WS/lib/src" "$WS/app/src" "$WS/solo/src"
cat > "$WS/lib/pion.toml" <<'TOML'
[package]
name = "lib"
version = "0.1.0"
TOML
cat > "$WS/lib/src/lib.pion" <<'PION'
pub fn add3(x : Int) -> Int {
  x + 3
}
PION
cat > "$WS/lib/src/lib_test.pion" <<'PION'
test "add3" {
  debug_assert(add3(1) == 4, "add3")
}
PION
cat > "$WS/app/pion.toml" <<'TOML'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
TOML
cat > "$WS/app/src/main.pion" <<'PION'
import "lib" as l

pub fn main(world : World) -> Int {
  io_println(world, "sum=" + l::add3(39).to_string())
  0
}
PION
cat > "$WS/solo/pion.toml" <<'TOML'
[package]
name = "solo"
version = "0.1.0"
TOML
cat > "$WS/solo/src/main.pion" <<'PION'
pub fn main(world : World) -> Int {
  io_println(world, "solo=" + twice(21).to_string())
  0
}
PION
cat > "$WS/solo/src/util.pion" <<'PION'
pub fn twice(x : Int) -> Int {
  x * 2
}
PION

# run <label> <pionc> <qbe> <rt>: check, native (workspace + multi-unit), Wasm32, test.
run() {
  L="$1"
  O="$TMP_DIR/out_$L"
  mkdir -p "$O"
  (
    cd "$WS"
    export PION_QBE="$3" PION_RT_LIB="$4" PION_CAS_TRACE=1
    "$2" check --json app > "$O/check.json" 2>> "$O/trace"
    "$2" build -o "$O/app" app 2>> "$O/trace"
    "$2" build --diag-compile="$O/solo.diag.json" -o "$O/solo" solo 2>> "$O/trace"
    "$2" build --target wasm32 -o "$O/app.wasm" app 2>> "$O/trace"
    "$2" test --json lib > "$O/test.json" 2>> "$O/trace"
  ) || fail "$L: a command failed: $(cat "$O/trace")"
  [ "$("$O/app")" = "sum=42" ] || fail "$L: app output"
  [ "$("$O/solo")" = "solo=42" ] || fail "$L: solo output"
  grep -q '"failed":0' "$O/test.json" && grep -q '"passed":1' "$O/test.json" || fail "$L: test result $(cat "$O/test.json")"
}
has() { grep -q -- "$2" "$TMP_DIR/out_$1/trace"; }
need() { has "$1" "$2" || fail "$1: expected '$2' in: $(cat "$TMP_DIR/out_$1/trace")"; }
never() { ! has "$1" "$2" || fail "$1: unexpected '$2' in: $(cat "$TMP_DIR/out_$1/trace")"; }
# units <label> hit|miss: all solo units hit (no miss) or all miss (no hit).
units() {
  python3 -S -c 'import json,sys; c=json.load(open(sys.argv[1]))["cas"]; w=sys.argv[2]
ok = c["miss"] == 0 and c["hit"] > 0 if w == "hit" else c["hit"] == 0 and c["miss"] > 0
sys.exit(0 if ok else 1)' "$TMP_DIR/out_$1/solo.diag.json" "$2" ||
    fail "$1: solo units should all $2: $(cat "$TMP_DIR/out_$1/solo.diag.json")"
}

# C (different compiler link id) misses every front key and shares nothing with A/B:
# run it in its own CAS overlapping A and B.
mkdir -p "$TMP_DIR/cas_c"
e2e_seed_ccver "$TMP_DIR/cas_c"
(
  export PION_CACHE_DIR="$TMP_DIR/cas_c"
  run C "$T/pionc_c" "$QBE" "$RT"
) > "$TMP_DIR/run_C.log" 2>&1 &
C_PID=$!

run A "$PIONC" "$QBE" "$RT"
need A '\[cas\] pkg=app MISS'

# Snapshot A's primed cache so Q runs independently alongside PROF/R/bare/simd/cpkg.
CAS_Q="$TMP_DIR/cas_q"
CAS_RBS="$TMP_DIR/cas_rbs"
cas_copy_tree "$TMP_DIR/cas" "$CAS_Q"
cas_copy_tree "$TMP_DIR/cas" "$CAS_RBS"

run B "$T/pionc_b" "$T/qbe_b" "$RT"
need B '\[cas\] pkg=app HIT'
need B '\[cas\] pkg=lib HIT'
never B '\[cas\] pkg=.* MISS'
need B '\[cas-check\] pkg=app HIT'
never B '\[cas-check\].* MISS'
need B '\[cas-wasm\] pkg=app HIT'
never B '\[cas-wasm\].* MISS'
need B '\[cas-wasm-bin\] HIT'
need B '\[cas\] bin=app MISS'
units B hit
cmp -s "$TMP_DIR/out_A/app.wasm" "$TMP_DIR/out_B/app.wasm" || fail "B: Wasm32 module differs"
echo "(1) same sources, other images: check / package / unit / Wasm32 keys HIT, executables relink -> OK"

# Start Q in its own snapshot of A's cache right after B finishes.
(
  export PION_CACHE_DIR="$CAS_Q"
  run Q "$PIONC" "$T/qbe_q" "$RT"
) > "$TMP_DIR/run_Q.log" 2>&1 &
Q_PID=$!

# Start (10)'s two profiling runtime builds (cc1 then cc2, sequential so C2 hits
# C1's --profile=alloc package entries cleanly) now, overlapping (2)..(8) and SELF_PID.
# The fake compilers of (10) and (11) switch the optimizer off (pion_rt.c also asks for it
# per function): those checks read which entries miss and hit, never the code, and it is
# four fifths of the cost of the two runtimes they build twice each.
REAL_CC="$(command -v cc)"
mkdir -p "$T/cc1" "$T/cc2"
for V in 1 2; do
  printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "e2e fake cc %s"; exit 0; fi\nexec "%s" "$@" -O0 "-Doptimize(...)=unused"\n' "$V" "$REAL_CC" > "$T/cc$V/cc"
  chmod +x "$T/cc$V/cc"
done
ccrun_prof() {
  L="$1"
  O="$TMP_DIR/out_$L"
  mkdir -p "$O"
  (
    cd "$WS"
    export PATH="$2:$PATH" CC=cc PION_SRC="$ROOT_DIR" PION_QBE="$QBE" PION_RT_LIB="$RT" PION_CAS_TRACE=1
    # --profile builds its own runtime (`libpionrt_prof.a`) from PION_SRC with the driver.
    env -u PION_RT_LIB -u PION_RT_PROF_LIB -u PION_RT_CLI_PROF_LIB "$T/pionc_b" build --profile=alloc -o "$O/app_prof" app 2>> "$O/trace_prof"
  )
}
(
  ccrun_prof C1 "$T/cc1" || exit 11
  ccrun_prof C2 "$T/cc2" || exit 12
) > "$TMP_DIR/prof.log" 2>&1 &
PROF_PID=$!

# Create (10)/(11)'s cpkg fixture and start (11)'s independent Android NDK clang check
# now (own CAS dir) so it overlaps (2)..(8) and (10).
mkdir -p "$WS/cpkg/src" "$WS/cpkg/csrc"
cat > "$WS/cpkg/pion.toml" <<'TOML'
[package]
name = "cpkg"
version = "0.1.0"

[link]
c_sources = ["csrc/seven.c"]
TOML
printf '#include <stdint.h>\nint64_t e2e_seven(void) { return 7; }\n' > "$WS/cpkg/csrc/seven.c"
cat > "$WS/cpkg/src/main.pion" <<'PION'
extern "C" fn e2e_seven() -> Int64

pub fn main(world : World) -> Int {
  io_println(world, "seven=" + unsafe { e2e_seven() }.to_string())
  0
}
PION
for V in 1 2; do
  NB="$T/ndk$V/toolchains/llvm/prebuilt/linux-x86_64/bin"
  mkdir -p "$NB"
  printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "e2e fake Android clang r%s"; exit 0; fi\nA=""\nfor a in "$@"; do case "$a" in --target=*|--sysroot=*) ;; *) A="$A $a" ;; esac; done\nexec "%s" $A -O0 "-Doptimize(...)=unused"\n' "$V" "$REAL_CC" > "$NB/x86_64-linux-android24-clang"
  chmod +x "$NB/x86_64-linux-android24-clang"
done
ndkrun() {
  L="$1"
  O="$TMP_DIR/out_$L"
  mkdir -p "$O"
  (
    cd "$WS"
    unset CC PION_ANDROID_CC ANDROID_NDK_ROOT ANDROID_HOME ANDROID_SDK_ROOT
    export ANDROID_NDK_HOME="$2" PION_QBE="$QBE" PION_RT_LIB="$RT" PION_CAS_TRACE=1 PION_CACHE_DIR="$TMP_DIR/cas_ndk"
    "$PIONC" build --target android_x64 -o "$O/cpkg" cpkg 2>> "$O/trace" || true
  )
}
(
  ndkrun N1 "$T/ndk1"
  need N1 '\[cas\] cstub=.*seven.c MISS'
  ndkrun N2 "$T/ndk2"
  need N2 '\[cas\] cstub=.*seven.c MISS'
  ndkrun N1b "$T/ndk1"
  need N1b '\[cas\] cstub=.*seven.c HIT'
) > "$TMP_DIR/ndk.log" 2>&1 &
NDK_PID=$!

# (12) The same sources really relinked with another linker option (a different
# `--build-id`, as a CI job with `cc -fuse-ld=gold` or a cache rebuilt by another
# recipe gives): pionc and its bytes differ, `front` does not, and a workspace with
# a git dependency and tests hits every front key; executables and test binaries
# relink. Needs the gate's `libpionrt_cli.a` beside its runtime and the sources.
# Runs last (self_relink_cases, at the end): the cold build started above overlaps everything before.
self_relink_cases() {
if [ "$SELF_OK" = 1 ]; then
  mkdir -p "$T/ccl" "$TMP_DIR/out_self"
  printf '#!/bin/sh\nexec %s "$@" -Wl,--build-id=md5\n' "$(command -v cc)" > "$T/ccl/cc"
  chmod +x "$T/ccl/cc"
  # Two links of the same objects (the second build only relinks): `cc` (the cold
  # build started at the top), then `cc -Wl,--build-id=md5`.
  _self_rc=0
  wait "$SELF_PID" || _self_rc=$?
  SELF_PID=""
  [ "$_self_rc" = 0 ] || fail "cold pionc build (exit $_self_rc): $(tail -n 20 "$TMP_DIR/self_k.log")"
  (
    cd "$ROOT_DIR"
    PION_NO_ELF_LINK=1 PION_CAS_TRACE=1 CC="$T/ccl/cc" PION_QBE="$QBE" PION_RT_LIB="$CLI_RT" PION_CACHE_DIR="$TMP_DIR/cas_self" \
      "$PIONC" build -o "$T/pionc_l" compiler/src/core compiler/src/cli 2> "$TMP_DIR/out_self/trace"
  ) > "$TMP_DIR/self.log" 2>&1 || fail "relink pionc: $(tail -n 20 "$TMP_DIR/self.log" "$TMP_DIR/out_self/trace" 2>/dev/null)"
  # A cold compiler build must seed the package summary for the first unchanged rebuild.
  need self '^\[cas\] fsum=core HIT '
  never self '^\[cas\] fsum=.* MISS '
  ! cmp -s "$T/pionc_k" "$T/pionc_l" || fail "the relinked pionc has the same bytes"
  PION_QBE="$QBE" PION_RT_LIB="$RT" "$T/pionc_k" doctor --json > "$T/doctor_k.json"
  PION_QBE="$QBE" PION_RT_LIB="$RT" "$T/pionc_l" doctor --json > "$T/doctor_l.json"
  python3 -S - "$T/doctor_k.json" "$T/doctor_l.json" <<'PY' || fail "relinked pionc cache_fp check failed"
import json, sys
k = json.load(open(sys.argv[1]))["cache_fp"]
l = json.load(open(sys.argv[2]))["cache_fp"]
assert l["mode"] == "semantic", "relinked pionc is not semantic"
assert l["front"] == k["front"], "relinked pionc: front differs"
assert l["host"] != k["host"], "relinked pionc: host equal"
PY
  GW="$TMP_DIR/gw"
  G="git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main -c commit.gpgsign=false"
  mkdir -p "$GW/src/glib/src" "$GW/gapp"
  printf '[package]\nname = "glib"\nversion = "1.0.0"\n' > "$GW/src/glib/pion.toml"
  printf 'pub fn answer() -> Int {\n  41\n}\n' > "$GW/src/glib/src/lib.pion"
  (cd "$GW/src/glib" && $G init -q && $G add -A && $G commit -q -m v1)
  GV="$(git -C "$GW/src/glib" rev-parse HEAD)"
  git clone -q --bare "$GW/src/glib" "$GW/glib.git"
  printf '[package]\nname = "gapp"\nversion = "0.1.0"\n\n[dependencies]\nglib = { git = "file://%s/glib.git", rev = "%s" }\n' "$GW" "$GV" > "$GW/gapp/pion.toml"
  printf 'import "glib"\n\npub fn main(w : World) -> Int {\n  io_println(w, (glib::answer() + 1).to_string())\n  0\n}\n' > "$GW/gapp/main.pion"
  printf 'import "glib"\n\ntest "answer" {\n  debug_assert(glib::answer() == 41, "answer")\n}\n' > "$GW/gapp/gapp_test.pion"
  grun() {
    L="$1"
    O="$TMP_DIR/out_$L"
    mkdir -p "$O"
    (
      cd "$GW"
      export PION_QBE="$QBE" PION_RT_LIB="$RT" PION_CAS_TRACE=1 PION_GIT_CACHE_DIR="$TMP_DIR/git"
      "$2" check --json gapp > "$O/check.json" 2>> "$O/trace"
      "$2" build -o "$O/gapp" gapp 2>> "$O/trace"
      "$2" test --json gapp > "$O/test.json" 2>> "$O/trace"
    ) || fail "$L: a command failed: $(cat "$O/trace")"
    [ "$("$O/gapp")" = "42" ] || fail "$L: gapp output"
    grep -q '"failed":0' "$O/test.json" || fail "$L: test $(cat "$O/test.json")"
  }
  # (13) A module `wasm-opt` shaped is a host tool's product: another pionc image never
  # reuses it, even with the same optimizer path and version; pionc's own raw module does.
  # Independent of (12)'s `grun` (uses its own cas_w / cas_wc and read-only $WS): run alongside it.
  mkdir -p "$T/wopt"
  cat > "$T/wopt/wasm-opt" <<'PY'
#!/usr/bin/env python3
import os, pathlib, sys
if "--version" in sys.argv:
    print("e2e opt 1.0")
    sys.exit(0)
i = sys.argv.index("-o")
data = pathlib.Path(sys.argv[i - 1]).read_bytes()
flavor = os.environ["E2E_WASM_FLAVOR"].encode()
pathlib.Path(sys.argv[i + 1]).write_bytes(data + bytes([0, 1 + 1 + len(flavor), 1, 120]) + flavor)
PY
  chmod +x "$T/wopt/wasm-opt"
  wrun() { # wrun <label> <pionc> <cas> <flavor> [raw]
    O="$TMP_DIR/out_$1"
    mkdir -p "$O"
    (
      cd "$WS"
      export PION_QBE="$QBE" PION_RT_LIB="$RT" PION_CAS_TRACE=1 PION_CACHE_DIR="$3" E2E_WASM_FLAVOR="$4"
      if [ "${5:-}" = raw ]; then export PION_NO_WASM_OPT=1; else export PION_WASM_OPT="$T/wopt/wasm-opt"; fi
      "$2" build --release --target wasm32 -o "$O/app.wasm" app 2>> "$O/trace"
    ) || fail "$1: wasm32 build failed: $(cat "$O/trace")"
  }
  (
    wrun WA "$T/pionc_k" "$TMP_DIR/cas_w" A
    wrun WB "$T/pionc_l" "$TMP_DIR/cas_w" B
    wrun WC "$T/pionc_l" "$TMP_DIR/cas_wc" B
    need WB '\[cas-wasm-bin\] MISS'
    cmp -s "$TMP_DIR/out_WB/app.wasm" "$TMP_DIR/out_WC/app.wasm" || fail "WB: another image reused A's wasm-opt output"
    ! cmp -s "$TMP_DIR/out_WA/app.wasm" "$TMP_DIR/out_WB/app.wasm" || fail "WA and WB modules equal"
    wrun RA "$T/pionc_k" "$TMP_DIR/cas_w" A raw
    wrun RB "$T/pionc_l" "$TMP_DIR/cas_w" B raw
    need RB '\[cas-wasm-bin\] HIT'
    cmp -s "$TMP_DIR/out_RA/app.wasm" "$TMP_DIR/out_RB/app.wasm" || fail "raw modules differ"
    echo "(13) wasm-opt output keyed on the pionc image (another image MISS, same bytes as cold); raw module HIT -> OK"
  ) > "$TMP_DIR/wopt13.log" 2>&1 &
  WOPT_PID=$!
  grun GA "$T/pionc_k"
  need GA '\[cas\] pkg=glib MISS'
  grun GL "$T/pionc_l"
  need GL '\[cas\] pkg=glib HIT'
  need GL '\[cas\] pkg=gapp HIT'
  never GL '\[cas\] pkg=.* MISS'
  never GL '\[cas-check\].* MISS'
  need GL '\[cas\] bin=gapp MISS'
  # `testmeta` is keyed by `front` (it names the test object): it HITs, and the
  # test binary (keyed by `host`) relinks from the reused test object.
  need GL '\[cas\] testmeta=gapp HIT okey='
  need GL '\[cas\] test=gapp MISS bin=.* obj=HIT'
  echo "(12) same sources relinked with another --build-id: pionc bytes and host differ, front equal; git dependency, package and testmeta keys HIT, executables and test binaries relink -> OK"
  _wopt_rc=0
  wait "$WOPT_PID" || _wopt_rc=$?
  WOPT_PID=""
  cat "$TMP_DIR/wopt13.log"
  [ "$_wopt_rc" = 0 ] || fail "(13) wasm-opt check failed (exit $_wopt_rc)"
else
  echo "(12) SKIP: no libpionrt_cli.a beside $RT or no compiler sources"
fi
}

_c_rc=0
wait "$C_PID" || _c_rc=$?
C_PID=""
[ "$_c_rc" -eq 0 ] || fail "C failed (exit $_c_rc): $(cat "$TMP_DIR/run_C.log")"
need C '\[cas\] pkg=app MISS'
need C '\[cas\] pkg=lib MISS'
need C '\[cas-check\] pkg=app MISS'
need C '\[cas-wasm\] pkg=app MISS'
units C miss
echo "(2) another compiler link id: every front key MISS -> OK"

_q_rc=0
wait "$Q_PID" || _q_rc=$?
Q_PID=""
[ "$_q_rc" -eq 0 ] || fail "Q failed (exit $_q_rc): $(cat "$TMP_DIR/run_Q.log")"
need Q '\[cas\] pkg=app MISS'
need Q '\[cas\] pkg=lib MISS'
need Q '\[cas-check\] pkg=app HIT'
need Q '\[cas-wasm\] pkg=app HIT'
units Q miss
echo "(3) another QBE source id: native object keys MISS, check / Wasm32 HIT -> OK"

(
  export PION_CACHE_DIR="$CAS_RBS"
  run R "$PIONC" "$QBE" "$T/libpionrt.a"
)
never R '\[cas\] pkg=.* MISS'
need R '\[cas-check\] pkg=app HIT'
need R '\[cas-wasm\] pkg=app HIT'
need R '\[cas\] bin=app MISS'
need R '\[cas\] testmeta=.* HIT okey='
never R '\[cas\] testmeta=.* MISS'
need R '\[cas\] test=.* MISS bin=.* obj=HIT'
units R hit
echo "(4) another libpionrt.a only: front keys and testmeta HIT, executables / test binaries relink -> OK"

# (6) `PION_QBE` as a bare name resolves in PATH once: the fingerprint reads the
# same file every `qbe` run uses.
mkdir -p "$T/p1" "$T/p2" "$T/p3"
cp "$QBE" "$T/p1/qbe"
# A QBE source id no earlier step used (Q's would hit Q's entries, correctly).
$PATCH qbeid "$QBE" "$T/p2/qbe" "$(printf '%s' "$LINK_ID" | tr '0123456789abcdef' 'fedcba9876543210')"
chmod +x "$T/p2/qbe"
bare() {
  L="$1"
  O="$TMP_DIR/out_$L"
  mkdir -p "$O"
  (
    cd "$WS"
    PATH="$2:$PATH" PION_QBE=qbe PION_RT_LIB="$RT" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_RBS" "$PIONC" build -o "$O/app" app 2>> "$O/trace"
  ) || fail "$L: build failed: $(cat "$O/trace")"
  [ "$("$O/app")" = "sum=42" ] || fail "$L: app output"
}
bare P1 "$T/p1"
need P1 '\[cas\] pkg=app HIT'
never P1 '\[cas\] pkg=.* MISS'
PATH="$T/p1:$PATH" PION_QBE=qbe PION_RT_LIB="$RT" "$PIONC" doctor --json > "$T/doctor_p1.json"
[ "$($PATCH doctor "$T/doctor_p1.json" front)" = "$FRONT_A" ] || fail "bare qbe name: doctor front differs from the absolute path's"
bare P2 "$T/p2"
need P2 '\[cas\] pkg=app MISS'
need P2 '\[cas\] pkg=lib MISS'
echo "(6) bare PION_QBE: same binary in PATH HIT, another QBE source in PATH MISS -> OK"

# (7) A qbe that exists but cannot be read: fail-closed (E_CACHE_FP), never a key without it.
cp "$QBE" "$T/p3/qbe"
chmod 000 "$T/p3/qbe"
if [ -r "$T/p3/qbe" ]; then
  echo "(7) SKIP: running as a user who can read mode-000 files"
else
  RC=0
  OUT="$(cd "$WS" && PION_QBE="$T/p3/qbe" PION_RT_LIB="$RT" "$PIONC" build -o "$TMP_DIR/unreadable" app 2>&1)" || RC=$?
  [ "$RC" -ne 0 ] || fail "unreadable qbe: build succeeded"
  printf '%s' "$OUT" | grep -q 'E_CACHE_FP' || fail "unreadable qbe: no E_CACHE_FP: $OUT"
  echo "(7) unreadable qbe: E_CACHE_FP, nothing built -> OK"
fi
chmod 644 "$T/p3/qbe"

# (8) Only libpionrt_simd.a changes (a fake i8 dot product): front keys and testmeta HIT,
# executables and test binaries relink, and the test sees the new archive.
mkdir -p "$WS/simdt/src" "$T/fake"
cat > "$WS/simdt/pion.toml" <<'TOML'
[package]
name = "simdt"
version = "0.1.0"
TOML
cat > "$WS/simdt/src/lib.pion" <<'PION'
pub fn dot4() -> Int {
  let a : Array[Int8] = Array::make(4, 0)
  let mut i = 0
  while i < 4 {
    a[i] = (1).to_int8()
    i += 1
  }
  simd_dot_i8(a, 0, a, 0, 4)
}
PION
cat > "$WS/simdt/src/lib_test.pion" <<'PION'
test "dot4" {
  debug_assert(dot4() == 4, "dot4")
}
PION
cat > "$T/fake/fake.c" <<'C'
#include <stdint.h>
int32_t pion_simd_i8_dot(void *a, int32_t a_is_bytes, int32_t a_off, void *b, int32_t b_off, int32_t len) {
  (void)a; (void)a_is_bytes; (void)a_off; (void)b; (void)b_off; (void)len;
  return 999999;
}
void pion_simd_fill_rgba8(void *dst, int32_t d_off, int32_t n, uint32_t rgba) { (void)dst; (void)d_off; (void)n; (void)rgba; }
int32_t pion_simd_strip_line4(void *loc, void *acc, void *lines, int32_t line_off, float tx, float ty) { (void)loc; (void)acc; (void)lines; (void)line_off; (void)tx; (void)ty; return 0; }
void pion_simd_lerp_f32(void *dst, void *a, void *b, void *w, int32_t n) { (void)dst; (void)a; (void)b; (void)w; (void)n; }
int32_t pion_simd_find_byte_bytes(void *b, int32_t start, int32_t end, int32_t byte) { (void)b; (void)start; (void)end; (void)byte; return -1; }
int32_t pion_simd_cmp_bytes(void *a, int32_t as, int32_t ae, void *b, int32_t bs, int32_t be) { (void)a; (void)as; (void)ae; (void)b; (void)bs; (void)be; return 0; }
int32_t pion_simd_count_chars_bytes(void *b, int32_t start, int32_t end) { (void)b; (void)start; (void)end; return 0; }
int64_t pion_simd_count_ones_u64(void *a, int32_t start, int32_t end) { (void)a; (void)start; (void)end; return 0; }
int32_t pion_simd_find_ctrl_or2_bytes(void *b, int32_t start, int32_t end, int32_t b0, int32_t b1) { (void)b; (void)start; (void)end; (void)b0; (void)b1; return -1; }
int32_t pion_simd_find_range_bytes(void *h, int32_t hs, int32_t he, void *n, int32_t ns, int32_t ne) { (void)h; (void)hs; (void)he; (void)n; (void)ns; (void)ne; return 0; }
uint32_t pion_simd_crc32_ieee_bytes(uint32_t crc, void *b, int32_t start, int32_t end) { (void)b; (void)start; (void)end; return crc; }
uint32_t pion_simd_crc32c_bytes(uint32_t crc, void *b, int32_t start, int32_t end) { (void)b; (void)start; (void)end; return crc; }
void pion_simd_blake3_hash4_chunks(void *k, void *d, int32_t off, uint64_t ctr, uint32_t flags, void *out) { (void)k; (void)d; (void)off; (void)ctr; (void)flags; (void)out; }
void pion_simd_blake3_hash4_chunks_batch(void *k, void *d, int32_t off, int32_t ng, uint64_t ctr, uint32_t flags, void *out) { (void)k; (void)d; (void)off; (void)ng; (void)ctr; (void)flags; (void)out; }
int32_t pion_simd_teddy_find1_bytes(void *h, int32_t s, int32_t e, void *m) { (void)h; (void)s; (void)e; (void)m; return -1; }
int32_t pion_simd_teddy_find2_bytes(void *h, int32_t s, int32_t e, void *m) { (void)h; (void)s; (void)e; (void)m; return -1; }
int32_t pion_simd_csv_masks_bytes(void *d, int32_t s, int32_t e, int32_t dl, int32_t q, void *od, void *oq, void *ol, void *oc) { (void)d; (void)s; (void)e; (void)dl; (void)q; (void)od; (void)oq; (void)ol; (void)oc; return 0; }
C
cc -c "$T/fake/fake.c" -o "$T/fake/fake.o"
rm -f "$T/fake/libpionrt_simd.a"
ar rcs "$T/fake/libpionrt_simd.a" "$T/fake/fake.o"
cp "$RT" "$T/fake/libpionrt.a"
simd() {
  L="$1"
  O="$TMP_DIR/out_$L"
  mkdir -p "$O"
  RC=0
  (
    cd "$WS"
    export PION_QBE="$QBE" PION_RT_LIB="$2" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_RBS"
    "$PIONC" build -o "$O/app" app 2>> "$O/trace"
    "$PIONC" test --json simdt > "$O/test.json" 2>> "$O/trace"
  ) || RC=$?
  echo "$RC"
}
[ -f "$(dirname -- "$RT")/libpionrt_simd.a" ] || fail "the gate has no libpionrt_simd.a next to $RT"
[ "$(simd S1 "$RT")" = 0 ] || fail "S1: real simd archive: $(cat "$TMP_DIR/out_S1/trace") $(cat "$TMP_DIR/out_S1/test.json")"
grep -q '"failed":0' "$TMP_DIR/out_S1/test.json" || fail "S1: test result $(cat "$TMP_DIR/out_S1/test.json")"
simd S2 "$T/fake/libpionrt.a" > /dev/null
never S2 '\[cas\] pkg=.* MISS'
need S2 '\[cas\] bin=app MISS'
need S2 '\[cas\] testmeta=simdt HIT okey='
never S2 '\[cas\] test=simdt HIT'
grep -q '"failed":1' "$TMP_DIR/out_S2/test.json" || fail "S2: the test did not run against the new libpionrt_simd.a: $(cat "$TMP_DIR/out_S2/test.json")"
echo "(8) only libpionrt_simd.a changes: front and testmeta HIT, executables / test binary relink, test sees it -> OK"

# (10) Host-toolchain entries key on the compiler's real identity, not its name:
# the same `cc` in PATH answering two different `--version`s (a C source object,
# the profiling runtime, the executable) never shares an entry.
# (cpkg fixture and (11)'s NDK_PID were started above beside PROF_PID.)

ccrun_cpkg() {
  L="$1"
  O="$TMP_DIR/out_$L"
  mkdir -p "$O"
  (
    cd "$WS"
    export PATH="$2:$PATH" CC=cc PION_SRC="$ROOT_DIR" PION_QBE="$QBE" PION_RT_LIB="$RT" PION_CAS_TRACE=1
    "$T/pionc_b" build -o "$O/cpkg" cpkg 2>> "$O/trace"
  ) || fail "$L: cpkg build failed: $(cat "$O/trace")"
  [ "$("$O/cpkg")" = "seven=7" ] || fail "$L: cpkg output"
}
ccrun_cpkg C1 "$T/cc1"
need C1 '\[cas\] cstub=.*seven.c MISS'
ccrun_cpkg C2 "$T/cc2"
need C2 '\[cas\] cstub=.*seven.c MISS'
need C2 '\[cas\] bin=cpkg MISS'
never C2 '\[cas\] pkg=.* MISS'
ccrun_cpkg C1b "$T/cc1"
need C1b '\[cas\] cstub=.*seven.c HIT'
need C1b '\[cas\] bin=cpkg HIT'
_prof_rc=0
wait "$PROF_PID" || _prof_rc=$?
PROF_PID=""
[ "$_prof_rc" = 0 ] || fail "profiling runtime builds failed (exit $_prof_rc): $(cat "$TMP_DIR/prof.log" "$TMP_DIR/out_C1/trace_prof" "$TMP_DIR/out_C2/trace_prof" 2>/dev/null || true)"
cat "$TMP_DIR/out_C1/trace_prof" >> "$TMP_DIR/out_C1/trace"
cat "$TMP_DIR/out_C2/trace_prof" >> "$TMP_DIR/out_C2/trace"
never C2 '\[cas\] pkg=.* MISS'
ccrun_prof C1b "$T/cc1" || fail "C1b: app_prof failed: $(cat "$TMP_DIR/out_C1b/trace_prof")"
cat "$TMP_DIR/out_C1b/trace_prof" >> "$TMP_DIR/out_C1b/trace"
NPROF="$(ls "$PION_CACHE_DIR/rt" 2>/dev/null | grep -c '^pion_rt_prof_.*\.a$' || true)"
[ "$NPROF" = 2 ] || fail "profiling runtime: want one archive per compiler identity (2), got $NPROF: $(ls "$PION_CACHE_DIR/rt" 2>/dev/null)"
echo "(10) same cc name, two compilers: C object, profiling runtime and executable miss; same compiler hits -> OK"

_ndk_rc=0
wait "$NDK_PID" || _ndk_rc=$?
NDK_PID=""
[ "$_ndk_rc" = 0 ] || fail "(11) Android NDK check failed (exit $_ndk_rc): $(cat "$TMP_DIR/ndk.log")"
echo "(11) two Android NDK clangs for one target: C objects keyed on the resolved compiler -> OK"

# `doctor --json` `cache_fp`: one `front` across images (their `host` differs), another for another compiler.
# Reuse A's and B's doctor outputs captured above (same PION_QBE / PION_RT_LIB / PION_CACHE_DIR).
PION_QBE="$QBE" PION_RT_LIB="$RT" "$T/pionc_c" doctor --json > "$T/doctor_c.json"
python3 -S - "$T/doctor.json" "$T/doctor_b.json" "$T/doctor_c.json" <<'PY' || fail "doctor cache_fp check failed"
import json, sys
a = json.load(open(sys.argv[1]))["cache_fp"]
b = json.load(open(sys.argv[2]))["cache_fp"]
c = json.load(open(sys.argv[3]))["cache_fp"]
assert a["mode"] == "semantic", f"doctor A not semantic: {a}"
assert a["front"] == b["front"], "front differs between images"
assert a["host"] != b["host"], "host equal between images"
assert a["front"] != c["front"], "front equal for another compiler"
PY
# The CI key is unchanged: it names the toolchain contents, so the images differ there.
K_A="$(PION_QBE="$QBE" PION_RT_LIB="$RT" "$PIONC" cache key --json --slot e2e | tail -n 1)"
K_B="$(PION_QBE="$T/qbe_b" PION_RT_LIB="$T/libpionrt.a" "$T/pionc_b" cache key --json --slot e2e | tail -n 1)"
[ "$K_A" != "$K_B" ] || fail "cache key equal between images: $K_A"
echo "(9) doctor cache_fp: one front across images (host differs), another for another compiler; cache key unchanged -> OK"
self_relink_cases
echo "PASS: cas_semantic_fp"
