#!/bin/sh
# Mutable `!Send` top-level globals stay thread-owned across `pion_enter_mt()`
# (`qbe_emit_const_root`, `mg_const_class == 2`):
#   1. Main program that enters MT through `scope`/`spawn` after its package
#      initialized: Array / Map / `mut`-field struct / `pub` Array globals are
#      published through `$__pion_mg_imm` (no immortalization while
#      single-threaded), while `Send`, closure and private `Send`-element
#      Array lookup tables proven read-only are still immortalized.
#      Workers read the frozen tables concurrently, take `Send` children of
#      mutable globals by capture
#      and over a `Channel`, and the main thread later drops them.
#      dev == release == Wasm32 output, release SSA shape, Wasm32 SSA without
#      the helper, exact `--profile=rc` atomic counts (the 40 frames after MT
#      add no atomic RC), and release objects under ASan + LSan and TSan.
#   2. `--no-main` host that calls `pion_enter_mt()` before the first FFI call:
#      the package initializes in MT on a worker thread, `$__pion_mg_imm`
#      immortalizes its mutable globals as before, and 8 host threads read
#      them concurrently (native and TSan).
#   3. The reverse order (`--no-main`): the package initializes in a
#      single-threaded warm-up, the host then calls `pion_enter_mt()` and 8
#      host threads read its `Send` globals (`ImmArray`, immutable struct) and
#      private read-only `Array[Send]` lookup table, which stay immortalized
#      and frozen (native and TSan); the warm-up's mutable global stays with
#      the main thread (SPEC.md §4.2 `pion_enter_mt` contract (5)).
#   4. Breaking contract (5) (`--no-main`): the warm-up's `mut`-field struct
#      global is read through `pion_rc_mg_load` before any dereference (SSA
#      order). A sequential single-threaded handoff to another OS thread, and
#      the owner after `pion_enter_mt()`, read and mutate it; a host thread
#      after `pion_enter_mt()` reading it through a scalar export (no RC), a
#      `c_fn_ptr` callback or an export that retains its `String` child must
#      abort with "wrong thread for global" before
#      reading its content (native, ASan, TSan), never count the child in
#      `shared_rc` and free it under its owner (the double free a host app hit).
#      A separate scalar export only touches a private Array[Int]: its owner
#      writes and reads after entering MT, and a foreign read must abort.
#      A public scalar FixedArray is already owned even before the first FFI call.
#   5. Concurrent first entry through a cross-unit `#any_thread` export,
#      both from cold startup and after single-threaded warm-up.
#   6. Borrowed managed-object parameters of bodied C exports (SPEC.md §4.2)
#      are owner-checked on entry by `pion_rc_param_owner` before the body
#      reads them and without RC (`String.length()` alone does no RC): same
#      thread, sequential ST handoff and frozen handles across threads pass,
#      `Ptr` and scalars are never treated as objects, Wasm32 has no check,
#      and a host thread passing the main thread's unfrozen `String` after
#      `pion_enter_mt()` aborts with "rc on non-owning thread" (native, ASan,
#      TSan).
# The packages and C hosts of 4 and 6 live in fixtures.sh, shared with
# run_windows.sh (the same hosts on Windows x64 threads, in scripts/test-windows.sh).
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
FIX_DIR="$TMP_DIR"
CR="$(printf '\r')"
trap 'rm -rf "$FIX_DIR"' EXIT
. "$SCRIPT_DIR/fixtures.sh"
CC_BIN="${CC:-cc}"
RT_NATIVE="${PION_RT_LIB:-$ROOT_DIR/runtime/pion_rt.c}"
SRC="$SCRIPT_DIR/mut_global_mt_owned.pion"
EXPECTED="mut_global_mt_owned tot=23695341 seen=40014 total=20 names=40 hold=shared-7 log=done"

# Sanitizer runtimes: reuse the gate's prebuilt archives (built by the same
# compiler), else build them once here before e2e_pair; only an unsupported
# sanitizer may skip.
san_lib() {
  PRE="$2"
  if [ -n "$PRE" ] && [ -s "$PRE" ] &&
    { [ ! -f "$PRE.cc" ] || [ "$(cat "$PRE.cc")" = "$CC_BIN" ]; }; then
    cp "$PRE" "$FIX_DIR/libpionrt_$1.a"
    return 0
  fi
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$1" "$FIX_DIR/libpionrt_$1.a" || SAN_RC=$?
  if [ "$SAN_RC" -eq 77 ]; then
    if [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
      echo "FAIL: -fsanitize=$1 required (PION_REQUIRE_SANITIZERS=1) but unavailable" >&2
      exit 1
    fi
    echo "  NOTE: -fsanitize=$1 unavailable on this toolchain; skipped"
    return 1
  fi
  [ "$SAN_RC" -eq 0 ] || { echo "FAIL: san-rt.sh $1 failed (exit $SAN_RC)" >&2; exit 1; }
}
HAVE_ASAN=0
HAVE_TSAN=0
if san_lib address "${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"; then HAVE_ASAN=1; fi
if san_lib thread "${PION_RT_TSAN_LIB:-${PION_TSAN_RT_LIB:-}}"; then HAVE_TSAN=1; fi
# LeakSanitizer only exists on Linux (Apple Clang ASan rejects detect_leaks=1).
LSAN=0
if [ "$(uname -s)" = Linux ]; then LSAN=1; fi

mgo_sec1() {
echo "=== [1/6] mutable globals stay owned by the main thread after spawn ==="
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build -o "$TMP_DIR/dev" "$SRC"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --emit-ssa "$TMP_DIR/rel.ssa" -o "$TMP_DIR/rel" "$SRC"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --emit-obj "$TMP_DIR/rel.o" "$SRC"
for BIN in dev rel; do
  OUT="$("$TMP_DIR/$BIN")"
  [ "$OUT" = "$EXPECTED" ] || { echo "FAIL: $BIN output '$OUT'" >&2; exit 1; }
done
W_OUT="$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" run --target wasm32 "$SRC")"
[ "$W_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 output '$W_OUT'" >&2; exit 1; }
echo "  dev == release == wasm32: $EXPECTED"

# Each runtime const root is published by the call right before its store.
root_call() {
  awk -v slot="\$pion_const_$1" '
    $1 == "storel" && $3 == slot { print prev; exit }
    { prev = $0 }' "$TMP_DIR/rel.ssa"
}
for C in NODES REG UI PUB_LOG HOLD NAMES; do
  case "$(root_call "$C")" in
    *'call $__pion_mg_imm(l '*) ;;
    *) echo "FAIL: mutable global $C must be published via \$__pion_mg_imm: '$(root_call "$C")'" >&2; exit 1 ;;
  esac
done
for C in LUT SHARED TOTAL; do
  case "$(root_call "$C")" in
    *'call $pion_rc_immortalize(l '*) ;;
    *) echo "FAIL: $C must stay immortalized: '$(root_call "$C")'" >&2; exit 1 ;;
  esac
done
[ "$(grep -c '^function \$__pion_mg_imm(l %o, l %s) {' "$TMP_DIR/rel.ssa")" = 1 ] ||
  { echo "FAIL: exactly one \$__pion_mg_imm helper expected" >&2; exit 1; }
awk '/^function \$__pion_mg_imm/,/^}/' "$TMP_DIR/rel.ssa" | grep -q 'loaduw \$pion_mt_flag' ||
  { echo "FAIL: \$__pion_mg_imm must test pion_mt_flag" >&2; exit 1; }
awk '/^function \$__pion_mg_imm/,/^}/' "$TMP_DIR/rel.ssa" | grep -q 'storel 1, %fp' ||
  { echo "FAIL: \$__pion_mg_imm must mark ST-published slot[1] = 1" >&2; exit 1; }
grep -q 'call \$pion_rc_mg_load(l \$pion_const_UI)' "$TMP_DIR/rel.ssa" ||
  { echo "FAIL: class-2 global reads must go through pion_rc_mg_load" >&2; exit 1; }
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/w.ssa" \
  -o "$TMP_DIR/w.wasm" "$SRC"
if grep -q '__pion_mg_imm\|pion_rc_mg_load' "$TMP_DIR/w.ssa"; then
  echo "FAIL: Wasm32 (one thread) must not emit \$__pion_mg_imm or pion_rc_mg_load" >&2
  exit 1
fi
echo "  release SSA: 6 mutable globals via \$__pion_mg_imm, 3 roots immortalized; Wasm32 without helper"

env -u PION_RT_LIB PION_CACHE_DIR="$CAS_DIR" "$PIONC" run --profile=rc --profile-out "$TMP_DIR/rc.json" "$SRC" >/dev/null
RC_LINE="$(python3 -S -c '
import json, sys
if hasattr(sys.stdout, "reconfigure"): sys.stdout.reconfigure(newline="\n")
rc = json.load(open(sys.argv[1]))["rc"]
print("%d %d %d" % (rc["atomic_inc"], rc["atomic_dec"], rc["destroy"]))' "$TMP_DIR/rc.json")"
RC_LINE="${RC_LINE%"$CR"}"
[ "$RC_LINE" = "16 32 59959" ] || {
  echo "FAIL: --profile=rc atomic_inc/atomic_dec/destroy '$RC_LINE' (expected '16 32 59959')" >&2
  exit 1
}
echo "  --profile=rc: atomic_inc=16 atomic_dec=32 destroy=59959"

for KIND in address thread; do
  if [ "$KIND" = address ] && [ "$HAVE_ASAN" = 0 ]; then continue; fi
  if [ "$KIND" = thread ] && [ "$HAVE_TSAN" = 0 ]; then continue; fi
  "$CC_BIN" "-fsanitize=$KIND" "$TMP_DIR/rel.o" "$FIX_DIR/libpionrt_$KIND.a" -lm -lpthread \
    -o "$TMP_DIR/rel_$KIND" || { echo "FAIL: $KIND link failed" >&2; exit 1; }
  SAN_OUT="$(ASAN_OPTIONS=halt_on_error=1:detect_leaks=$LSAN TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/rel_$KIND")" ||
    { echo "FAIL: -fsanitize=$KIND run failed" >&2; exit 1; }
  [ "$SAN_OUT" = "$EXPECTED" ] || { echo "FAIL: -fsanitize=$KIND output '$SAN_OUT'" >&2; exit 1; }
  echo "  -fsanitize=$KIND: OK"
done
}

mgo_sec2() {
echo "=== [2/6] package initialized after host pion_enter_mt(): mutable globals immortalized ==="
cat > "$TMP_DIR/late.pion" <<'PION'
pub struct Payload {
  pub tag : Int
  pub text : String
}

pub let ITEMS : Array[Payload] = [
  Payload::{ tag: 11, text: "one_" + (1).to_string() },
  Payload::{ tag: 22, text: "two_" + (2).to_string() },
  Payload::{ tag: 33, text: "three_" + (3).to_string() },
]

let INDEX : Map[String, Payload] = Map([("k", Payload::{ tag: 44, text: "four_" + (4).to_string() })])

pub extern "C" fn ffi_late_read(iters : Int) -> Int = "pion_mgo_late_read" {
  let mut sum = 0
  let mut i = 0
  while i < iters {
    let p = ITEMS[i % 3]
    sum = sum + p.tag + p.text.length()
    match INDEX.get("k") {
      Some(q) => sum = sum + q.tag + q.text.length()
      None => ()
    }
    i = i + 1
  }
  sum
}
PION
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/late.o" \
  --emit-ssa "$TMP_DIR/late.ssa" "$TMP_DIR/late.pion"
[ "$(grep -c 'call \$__pion_mg_imm(l ' "$TMP_DIR/late.ssa")" = 2 ] ||
  { echo "FAIL: ITEMS and INDEX must be published via \$__pion_mg_imm" >&2; exit 1; }
cat > "$TMP_DIR/late_host.c" <<'EOF'
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include "pion_rt.h"

extern int32_t pion_mgo_late_read(int32_t iters);

#define NTHREADS 8
static int32_t g_sum[NTHREADS];

static void *worker(void *p) {
    int32_t *out = (int32_t *)p;
    int32_t t = 0;
    for (int i = 0; i < 200; i++) t += pion_mgo_late_read(30);
    *out = t;
    return NULL;
}

int main(void) {
    pion_enter_mt();
    pthread_t th[NTHREADS];
    for (int i = 0; i < NTHREADS; i++) pthread_create(&th[i], NULL, worker, &g_sum[i]);
    for (int i = 0; i < NTHREADS; i++) pthread_join(th[i], NULL);
    /* 10 * ((11+5) + (22+5) + (33+7)) + 30 * (44+6) = 830 + 1500 per call */
    for (int i = 0; i < NTHREADS; i++) {
        if (g_sum[i] != 2330 * 200) {
            fprintf(stderr, "FAIL: worker %d sum=%d\n", i, g_sum[i]);
            return 1;
        }
    }
    printf("late_init_ok threads=%d sum=%d\n", NTHREADS, g_sum[0]);
    return 0;
}
EOF
"$CC_BIN" -O2 -I"$ROOT_DIR/runtime" "$TMP_DIR/late_host.c" "$TMP_DIR/late.o" "$RT_NATIVE" \
  -lm -lpthread -o "$TMP_DIR/late_host"
LATE_OUT="$("$TMP_DIR/late_host")"
[ "$LATE_OUT" = "late_init_ok threads=8 sum=466000" ] || { echo "FAIL: late host '$LATE_OUT'" >&2; exit 1; }
echo "  native: $LATE_OUT"
if [ "$HAVE_TSAN" = 1 ]; then
  "$CC_BIN" -O1 -g -fsanitize=thread -I"$ROOT_DIR/runtime" "$TMP_DIR/late_host.c" "$TMP_DIR/late.o" \
    "$FIX_DIR/libpionrt_thread.a" -lm -lpthread -o "$TMP_DIR/late_tsan"
  TSAN_OUT="$(TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/late_tsan")" ||
    { echo "FAIL: late host under TSan" >&2; exit 1; }
  [ "$TSAN_OUT" = "$LATE_OUT" ] || { echo "FAIL: TSan output '$TSAN_OUT'" >&2; exit 1; }
  echo "  TSan: OK"
fi

# Immortalized mutable top-level Bytes (inline and separate buffer) after host
# pion_enter_mt(): take_imm copies contents and still clears receiver len to 0.
cat > "$TMP_DIR/late_bytes.pion" <<'PION'
pub let B_SMALL : Bytes = {
  let b = Bytes::new(3)
  b[0] = b'a'
  b[1] = b'b'
  b[2] = b'c'
  b
}
pub let B_LARGE : Bytes = {
  let b = Bytes::new(512)
  b[0] = b'A'
  b[511] = b'Z'
  b
}
pub extern "C" fn ffi_late_bytes_take() -> Int = "pion_mgo_late_bytes_take" {
  let s_im = B_SMALL.take_imm()
  let l_im = B_LARGE.take_imm()
  let mut ok = 0
  if B_SMALL.length() == 0 { ok = ok + 1 }
  if s_im.length() == 3 && s_im[0] == b'a' && s_im[2] == b'c' { ok = ok + 2 }
  if B_LARGE.length() == 0 { ok = ok + 4 }
  if l_im.length() == 512 && l_im[0] == b'A' && l_im[511] == b'Z' { ok = ok + 8 }
  ok
}
PION
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/late_bytes.o" \
  --emit-ssa "$TMP_DIR/late_bytes.ssa" "$TMP_DIR/late_bytes.pion"
[ "$(grep -c 'call \$__pion_mg_imm(l ' "$TMP_DIR/late_bytes.ssa")" = 2 ] ||
  { echo "FAIL: B_SMALL and B_LARGE must be published via \$__pion_mg_imm" >&2; exit 1; }
cat > "$TMP_DIR/late_bytes_host.c" <<'EOF'
#include <stdio.h>
#include "pion_rt.h"
extern int32_t pion_mgo_late_bytes_take(void);
int main(void) {
    pion_enter_mt();
    int32_t r = pion_mgo_late_bytes_take();
    if (r != 15) {
        fprintf(stderr, "FAIL: late_bytes mask=%d (expected 15)\n", r);
        return 1;
    }
    printf("late_bytes_ok\n");
    return 0;
}
EOF
"$CC_BIN" -O2 -I"$ROOT_DIR/runtime" "$TMP_DIR/late_bytes_host.c" "$TMP_DIR/late_bytes.o" "$RT_NATIVE" \
  -lm -lpthread -o "$TMP_DIR/late_bytes_host"
LB_OUT="$("$TMP_DIR/late_bytes_host")"
[ "$LB_OUT" = "late_bytes_ok" ] || { echo "FAIL: late_bytes host '$LB_OUT'" >&2; exit 1; }
if [ "$HAVE_ASAN" = 1 ]; then
  "$CC_BIN" -O1 -g -fsanitize=address -I"$ROOT_DIR/runtime" "$TMP_DIR/late_bytes_host.c" "$TMP_DIR/late_bytes.o" \
    "$FIX_DIR/libpionrt_address.a" -lm -lpthread -o "$TMP_DIR/late_bytes_asan"
  LB_ASAN="$(ASAN_OPTIONS=halt_on_error=1:detect_leaks=0:max_free_fill_size=65536:free_fill_byte=221 "$TMP_DIR/late_bytes_asan")" ||
    { echo "FAIL: late_bytes under ASan" >&2; exit 1; }
  [ "$LB_ASAN" = "late_bytes_ok" ] || { echo "FAIL: late_bytes ASan '$LB_ASAN'" >&2; exit 1; }
fi
echo "  late_bytes: OK"
}

mgo_sec3() {
echo "=== [3/6] single-threaded warm-up, then host pion_enter_mt(): Send / read-only tables stay frozen ==="
cat > "$TMP_DIR/warm.pion" <<'PION'
pub struct Payload {
  pub tag : Int
  pub text : String
}

let TABLE : Array[Payload] = [
  Payload::{ tag: 11, text: "one_" + (1).to_string() },
  Payload::{ tag: 22, text: "two_" + (2).to_string() },
  Payload::{ tag: 33, text: "three_" + (3).to_string() },
]

let NAMES : ImmArray[String] = ImmArray::from_array(["n" + (4).to_string(), "nn" + (5).to_string()])

pub let FIRST : Payload = Payload::{ tag: 44, text: "four_" + (4).to_string() }

let WARM : Array[Int] = []

pub extern "C" fn ffi_warm() -> Int = "pion_mgo_warm" {
  WARM.push(1)
  WARM.length()
}

pub extern "C" fn ffi_warm_read(iters : Int) -> Int = "pion_mgo_warm_read" {
  let mut sum = 0
  let mut i = 0
  while i < iters {
    let p = TABLE[i % 3]
    sum = sum + p.tag + p.text.length() + NAMES[i % 2].length() + FIRST.text.length()
    i = i + 1
  }
  sum
}
PION
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/warm.o" \
  --emit-ssa "$TMP_DIR/warm.ssa" "$TMP_DIR/warm.pion"
for C in TABLE NAMES FIRST; do
  case "$(awk -v slot="\$pion_const_$C" '$1 == "storel" && $3 == slot { print prev; exit } { prev = $0 }' "$TMP_DIR/warm.ssa")" in
    *'call $pion_rc_immortalize(l '*) ;;
    *) echo "FAIL: $C must stay immortalized" >&2; exit 1 ;;
  esac
done
cat > "$TMP_DIR/warm_host.c" <<'EOF'
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include "pion_rt.h"

extern int32_t pion_mgo_warm(void);
extern int32_t pion_mgo_warm_read(int32_t iters);

#define NTHREADS 8
static int32_t g_sum[NTHREADS];

static void *worker(void *p) {
    int32_t *out = (int32_t *)p;
    int32_t t = 0;
    for (int i = 0; i < 200; i++) t += pion_mgo_warm_read(30);
    *out = t;
    return NULL;
}

int main(void) {
    /* Single-threaded warm-up initializes the package on this (tid 1) thread. */
    if (pion_mgo_warm() != 1 || pion_mgo_warm_read(3) <= 0) return 1;
    pion_enter_mt();
    pthread_t th[NTHREADS];
    for (int i = 0; i < NTHREADS; i++) pthread_create(&th[i], NULL, worker, &g_sum[i]);
    for (int i = 0; i < NTHREADS; i++) pthread_join(th[i], NULL);
    /* 10 * ((11+5) + (22+5) + (33+7)) + 15 * (2 + 3) + 30 * 6 = 830 + 75 + 180 per call */
    for (int i = 0; i < NTHREADS; i++) {
        if (g_sum[i] != 1085 * 200) {
            fprintf(stderr, "FAIL: worker %d sum=%d\n", i, g_sum[i]);
            return 1;
        }
    }
    printf("warm_then_mt_ok threads=%d sum=%d warm=%d\n", NTHREADS, g_sum[0], pion_mgo_warm());
    return 0;
}
EOF
"$CC_BIN" -O2 -I"$ROOT_DIR/runtime" "$TMP_DIR/warm_host.c" "$TMP_DIR/warm.o" "$RT_NATIVE" \
  -lm -lpthread -o "$TMP_DIR/warm_host"
WARM_OUT="$("$TMP_DIR/warm_host")"
[ "$WARM_OUT" = "warm_then_mt_ok threads=8 sum=217000 warm=2" ] || { echo "FAIL: warm host '$WARM_OUT'" >&2; exit 1; }
echo "  native: $WARM_OUT"
if [ "$HAVE_TSAN" = 1 ]; then
  "$CC_BIN" -O1 -g -fsanitize=thread -I"$ROOT_DIR/runtime" "$TMP_DIR/warm_host.c" "$TMP_DIR/warm.o" \
    "$FIX_DIR/libpionrt_thread.a" -lm -lpthread -o "$TMP_DIR/warm_tsan"
  TSAN_OUT="$(TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/warm_tsan")" ||
    { echo "FAIL: warm host under TSan" >&2; exit 1; }
  [ "$TSAN_OUT" = "$WARM_OUT" ] || { echo "FAIL: TSan output '$TSAN_OUT'" >&2; exit 1; }
  echo "  TSan: OK"
fi
}

mgo_sec4() {
echo "=== [4/6] host thread touching a single-threaded mutable global after pion_enter_mt() aborts before reading content ==="
mgo_write_owned "$TMP_DIR"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/owned.o" \
  --emit-ssa "$TMP_DIR/owned.ssa" "$TMP_DIR/owned.pion"
for C in STATE COUNTS; do
  grep -q 'call \$__pion_mg_imm(l .*l \$pion_const_'"$C"')' "$TMP_DIR/owned.ssa" ||
    { echo "FAIL: $C must be published via \$__pion_mg_imm" >&2; exit 1; }
  grep -Fq "call \$pion_rc_mg_load(l \$pion_const_$C)" "$TMP_DIR/owned.ssa" ||
    { echo "FAIL: $C must use guarded reads" >&2; exit 1; }
  grep -Fq "data \$pion_const_$C = align 8 { z 16 }" "$TMP_DIR/owned.ssa" ||
    { echo "FAIL: $C must have a 16-byte guarded slot" >&2; exit 1; }
done
# SSA order proof: no raw loadl of $pion_const_STATE, and every matched function
# that loads STATE via pion_rc_mg_load derives a subsequent field load from the
# guarded pointer (reset per function).
if grep -q 'loadl \$pion_const_STATE' "$TMP_DIR/owned.ssa"; then
  echo "FAIL: owned.ssa must not directly load \$pion_const_STATE" >&2
  exit 1
fi
awk '
/^(export )?function w \$(pion_mgo_state_hits|pion_fn_private_read_hits)\(/ {
  in_fn = 1; reg = ""; seen_load = 0; next
}
in_fn && /^\}/ {
  if (reg != "") {
    if (!seen_load) bad = 1
    checked++
  }
  in_fn = 0; next
}
in_fn {
  if ($0 ~ /=l call \$pion_rc_mg_load\(l \$pion_const_STATE\)/) {
    reg = $1
  } else if (reg != "" && $0 ~ ("loadsw " reg "($|[^0-9A-Za-z_])")) {
    seen_load = 1
  } else if (reg == "" && $0 ~ /loadsw /) {
    bad = 1
  }
}
END { exit !(checked >= 1 && !bad) }
' "$TMP_DIR/owned.ssa" ||
  { echo "FAIL: pion_rc_mg_load must precede derived field load in pion_mgo_state_hits/private_read_hits" >&2; exit 1; }
"$CC_BIN" -O2 -I"$ROOT_DIR/runtime" "$TMP_DIR/owned_host.c" "$TMP_DIR/owned.o" "$RT_NATIVE" \
  -lm -lpthread -o "$TMP_DIR/owned_host"
HO_OUT="$("$TMP_DIR/owned_host" handoff)"
[ "$HO_OUT" = "$MGO_HO_EXPECTED" ] || { echo "FAIL: handoff '$HO_OUT'" >&2; exit 1; }
echo "  native (handoff+owner): $HO_OUT"
mgo_expect_table_owners native "$TMP_DIR/owned_host"
for MODE in scalar cb touch array_foreign static_foreign; do
  mgo_expect_mg_owner native "$TMP_DIR/owned_host" "$MODE"
done
for KIND in address thread; do
  if [ "$KIND" = address ] && [ "$HAVE_ASAN" = 0 ]; then continue; fi
  if [ "$KIND" = thread ] && [ "$HAVE_TSAN" = 0 ]; then continue; fi
  "$CC_BIN" -O1 -g "-fsanitize=$KIND" -I"$ROOT_DIR/runtime" "$TMP_DIR/owned_host.c" "$TMP_DIR/owned.o" \
    "$FIX_DIR/libpionrt_$KIND.a" -lm -lpthread -o "$TMP_DIR/owned_$KIND"
  SAN_HO="$(ASAN_OPTIONS=halt_on_error=1:detect_leaks=$LSAN TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/owned_$KIND" handoff)" ||
    { echo "FAIL: -fsanitize=$KIND handoff failed" >&2; exit 1; }
  [ "$SAN_HO" = "$HO_OUT" ] || { echo "FAIL: -fsanitize=$KIND handoff '$SAN_HO'" >&2; exit 1; }
  echo "  -fsanitize=$KIND (handoff+owner): OK"
  mgo_expect_table_owners "-fsanitize=$KIND" "$TMP_DIR/owned_$KIND" \
    ASAN_OPTIONS=halt_on_error=1:detect_leaks=$LSAN TSAN_OPTIONS=halt_on_error=1
  for MODE in scalar cb touch array_foreign static_foreign; do
    mgo_expect_mg_owner "-fsanitize=$KIND" "$TMP_DIR/owned_$KIND" "$MODE" \
      ASAN_OPTIONS=halt_on_error=1:detect_leaks=0 TSAN_OPTIONS=halt_on_error=1
  done
done
}

mgo_sec5() {
echo "=== [5/6] cross-unit #any_thread export enters MT before concurrent host calls ==="
mkdir -p "$TMP_DIR/xu_pkg"
cat > "$TMP_DIR/xu_pkg/xu_data.pion" <<'PION'
pub struct XuItem {
  pub tag : Int
  pub text : String
}

let XU_TABLE : Array[XuItem] = [
  XuItem::{ tag: 10, text: "aa_" + (1).to_string() },
  XuItem::{ tag: 20, text: "bbb_" + (2).to_string() },
]

pub let XU_SCALE : Int = 3

let XU_WARM : Array[Int] = []

fn xu_read_clean(i : Int) -> Int {
  let item = XU_TABLE[i % 2]
  (item.tag + item.text.length()) * XU_SCALE
}

pub extern "C" fn ffi_xu_warm() -> Int = "pion_mgo_xu_warm" {
  XU_WARM.push(1)
  XU_WARM.length()
}
PION
cat > "$TMP_DIR/xu_pkg/xu_entry.pion" <<'PION'
#any_thread
pub extern "C" fn ffi_xu_any_thread(iters : Int) -> Int = "pion_mgo_xu_any_thread" {
  let mut sum = 0
  let mut i = 0
  while i < iters {
    sum = sum + xu_read_clean(i)
    i = i + 1
  }
  sum
}
PION
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/xu.o" \
  "$TMP_DIR/xu_pkg/xu_data.pion" "$TMP_DIR/xu_pkg/xu_entry.pion"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-staticlib "$TMP_DIR/libxu.a" \
  "$TMP_DIR/xu_pkg/xu_data.pion" "$TMP_DIR/xu_pkg/xu_entry.pion"
cat > "$TMP_DIR/xu_host.c" <<'EOF'
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include "pion_rt.h"

extern int32_t pion_mgo_xu_warm(void);
extern int32_t pion_mgo_xu_any_thread(int32_t iters);

#define NTHREADS 8
static int32_t g_xu_sum[NTHREADS];
static uint64_t g_xu_tid[NTHREADS];
static _Atomic int ready;

static void *xu_worker(void *p) {
    int32_t *out = (int32_t *)p;
    atomic_fetch_add_explicit(&ready, 1, memory_order_acq_rel);
    while (atomic_load_explicit(&ready, memory_order_acquire) != NTHREADS)
        sched_yield();
    int32_t t = pion_mgo_xu_any_thread(20);
    g_xu_tid[out - g_xu_sum] = pion_cur_tid();
    for (int i = 1; i < 200; i++) t += pion_mgo_xu_any_thread(20);
    *out = t;
    return NULL;
}

int main(int argc, char **argv) {
    (void)argv;
    /* In warm mode, publish a deferred root before the workers enter. */
    if (argc > 1 && pion_mgo_xu_warm() != 1) return 1;
    if (atomic_load(&pion_mt_flag) != 0) return 1;
    pthread_t th[NTHREADS];
    for (int i = 0; i < NTHREADS; i++) {
        if (pthread_create(&th[i], NULL, xu_worker, &g_xu_sum[i]) != 0) return 2;
    }
    for (int i = 0; i < NTHREADS; i++) {
        if (pthread_join(th[i], NULL) != 0) return 3;
    }
    /* per call (20 iters): 10 * ((10+4)*3 + (20+5)*3) = 10 * (42 + 75) = 1170 */
    for (int i = 0; i < NTHREADS; i++) {
        if (g_xu_tid[i] == 0) return 4;
        for (int j = 0; j < i; j++) {
            if (g_xu_tid[j] == g_xu_tid[i]) return 4;
        }
        if (g_xu_sum[i] != 1170 * 200) {
            fprintf(stderr, "FAIL: xu worker %d sum=%d\n", i, g_xu_sum[i]);
            return 4;
        }
    }
    if (atomic_load(&pion_mt_flag) != 1) return 5;
    printf("xu_any_thread_ok threads=%d sum=%d\n", NTHREADS, g_xu_sum[0]);
    return 0;
}
EOF
"$CC_BIN" -O2 -I"$ROOT_DIR/runtime" "$TMP_DIR/xu_host.c" "$TMP_DIR/xu.o" "$RT_NATIVE" \
  -lm -lpthread -o "$TMP_DIR/xu_host"
"$CC_BIN" -O2 -I"$ROOT_DIR/runtime" "$TMP_DIR/xu_host.c" "$TMP_DIR/libxu.a" "$RT_NATIVE" \
  -lm -lpthread -o "$TMP_DIR/xu_archive_host"
XU_EXPECTED="xu_any_thread_ok threads=8 sum=234000"
for HOST in "$TMP_DIR/xu_host" "$TMP_DIR/xu_archive_host"; do
  [ "$("$HOST")" = "$XU_EXPECTED" ] || { echo "FAIL: cold concurrent entry ($HOST)" >&2; exit 1; }
  [ "$("$HOST" warm)" = "$XU_EXPECTED" ] || { echo "FAIL: warm concurrent entry ($HOST)" >&2; exit 1; }
done
echo "  native (cold and warm, object and archive): $XU_EXPECTED"
if [ "$HAVE_TSAN" = 1 ]; then
  "$CC_BIN" -O1 -g -fsanitize=thread -I"$ROOT_DIR/runtime" "$TMP_DIR/xu_host.c" "$TMP_DIR/xu.o" \
    "$FIX_DIR/libpionrt_thread.a" -lm -lpthread -o "$TMP_DIR/xu_tsan"
  XU_TSAN_OUT="$(TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/xu_tsan")" ||
    { echo "FAIL: xu host under TSan" >&2; exit 1; }
  [ "$XU_TSAN_OUT" = "$XU_EXPECTED" ] || { echo "FAIL: xu TSan output '$XU_TSAN_OUT'" >&2; exit 1; }
  [ "$(TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/xu_tsan" warm)" = "$XU_EXPECTED" ] ||
    { echo "FAIL: warm concurrent entry under TSan" >&2; exit 1; }
  echo "  TSan (cold and warm): OK"
fi
}

mgo_sec6() {
echo "=== [6/6] bodied C export: borrowed object params are owner-checked before the body, without RC ==="
mgo_write_pc "$TMP_DIR"
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/pc.o" \
  --emit-ssa "$TMP_DIR/pc.ssa" "$TMP_DIR/pc.pion"
# SSA order: the check on %p0 precedes every load of the body; the borrowed
# parameter is never retained/released; Int/Ptr/Double params are not checked.
awk '
/^export function w \$pion_pc_len\(/ { in_fn = 1; next }
in_fn && /^\}/ { in_fn = 0; next }
in_fn {
  if ($0 ~ /call \$pion_rc_param_owner\(l %p0\)/) { if (seen_load) bad = 1; checked++ }
  else if ($0 ~ /load/) seen_load = 1
  if ($0 ~ /pion_rc_(inc|dec)/) bad = 1
}
END { exit !(checked == 1 && !bad) }
' "$TMP_DIR/pc.ssa" ||
  { echo "FAIL: pion_pc_len must owner-check %p0 before any load and without RC" >&2; exit 1; }
if awk '/^export function w \$pion_pc_scalar\(/,/^\}/' "$TMP_DIR/pc.ssa" | grep -q 'pion_rc_param_owner'; then
  echo "FAIL: Int/Ptr/Double params must not be owner-checked" >&2
  exit 1
fi
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --target wasm32 --release --no-main --emit-ssa "$TMP_DIR/pc_w.ssa" -o "$TMP_DIR/pc.wasm" \
  "$TMP_DIR/pc.pion"
if grep -q 'pion_rc_param_owner' "$TMP_DIR/pc_w.ssa"; then
  echo "FAIL: Wasm32 must not emit pion_rc_param_owner" >&2
  exit 1
fi
"$CC_BIN" -O2 -I"$ROOT_DIR/runtime" "$TMP_DIR/pc_host.c" "$TMP_DIR/pc.o" "$RT_NATIVE" \
  -lm -lpthread -o "$TMP_DIR/pc_host"
PC_OUT="$("$TMP_DIR/pc_host" ok)"
[ "$PC_OUT" = "$MGO_PC_EXPECTED" ] || { echo "FAIL: pc host '$PC_OUT'" >&2; exit 1; }
echo "  native (same thread, ST handoff, frozen, Ptr/scalar): $PC_OUT"
mgo_expect_param_owner native "$TMP_DIR/pc_host"
for KIND in address thread; do
  if [ "$KIND" = address ] && [ "$HAVE_ASAN" = 0 ]; then continue; fi
  if [ "$KIND" = thread ] && [ "$HAVE_TSAN" = 0 ]; then continue; fi
  "$CC_BIN" -O1 -g "-fsanitize=$KIND" -I"$ROOT_DIR/runtime" "$TMP_DIR/pc_host.c" "$TMP_DIR/pc.o" \
    "$FIX_DIR/libpionrt_$KIND.a" -lm -lpthread -o "$TMP_DIR/pc_$KIND"
  SAN_PC="$(ASAN_OPTIONS=halt_on_error=1:detect_leaks=$LSAN TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/pc_$KIND" ok)" ||
    { echo "FAIL: -fsanitize=$KIND pc host failed" >&2; exit 1; }
  [ "$SAN_PC" = "$PC_OUT" ] || { echo "FAIL: -fsanitize=$KIND pc host '$SAN_PC'" >&2; exit 1; }
  echo "  -fsanitize=$KIND (same thread, ST handoff, frozen, Ptr/scalar): OK"
  mgo_expect_param_owner "-fsanitize=$KIND" "$TMP_DIR/pc_$KIND" \
    ASAN_OPTIONS=halt_on_error=1:detect_leaks=0 TSAN_OPTIONS=halt_on_error=1
done
}

mgo_pair_a() {
  TMP_DIR="$TMP_DIR/mgo_a"
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
  mgo_sec1
  mgo_sec2
  mgo_sec6
}

mgo_pair_b() {
  TMP_DIR="$TMP_DIR/mgo_b"
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
  mgo_sec3
  mgo_sec4
  mgo_sec5
}

e2e_pair mgo_pair_a mgo_pair_b
echo "[PASS] mut_global_mt_owned"
