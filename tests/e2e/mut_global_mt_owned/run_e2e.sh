#!/bin/sh
# Mutable `!Send` top-level globals stay thread-owned across `pion_enter_mt()`
# (`qbe_emit_const_root`, `mg_const_class == 2`):
#   1. Main program that enters MT through `scope`/`spawn` after its package
#      initialized: Array / Map / `mut`-field struct / `pub` Array globals are
#      published through `$__pion_mg_imm` (no immortalization while
#      single-threaded), while `Send`, closure and private `Send`-element
#      Array globals (read-only lookup tables, or mutated ones whose class
#      depends on other files) are still immortalized; workers read the frozen
#      ones concurrently, take `Send` children of mutable globals by capture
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
#   4. Breaking contract (5) (`--no-main`): after the same warm-up and
#      `pion_enter_mt()`, a host thread reads the warm-up's `mut`-field struct
#      global through a release (inline RC) export. Its retain of the global's
#      tid-1 child must abort with "rc on non-owning thread" (native, ASan,
#      TSan), never count it in `shared_rc` and free it under its owner (the
#      double free a host app hit).
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
CC_BIN="${CC:-cc}"
RT_NATIVE="${PION_RT_LIB:-$ROOT_DIR/runtime/pion_rt.c}"
SRC="$SCRIPT_DIR/mut_global_mt_owned.pion"
EXPECTED="mut_global_mt_owned tot=23695341 seen=40014 total=20 names=40 hold=shared-7 log=done"

echo "=== [1/4] mutable globals stay owned by the main thread after spawn ==="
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
for C in NODES REG UI PUB_LOG HOLD; do
  case "$(root_call "$C")" in
    *'call $__pion_mg_imm(l '*) ;;
    *) echo "FAIL: mutable global $C must be published via \$__pion_mg_imm: '$(root_call "$C")'" >&2; exit 1 ;;
  esac
done
for C in NAMES LUT SHARED TOTAL; do
  case "$(root_call "$C")" in
    *'call $pion_rc_immortalize(l '*) ;;
    *) echo "FAIL: $C must stay immortalized: '$(root_call "$C")'" >&2; exit 1 ;;
  esac
done
[ "$(grep -c '^function \$__pion_mg_imm(l %o) {' "$TMP_DIR/rel.ssa")" = 1 ] ||
  { echo "FAIL: exactly one \$__pion_mg_imm helper expected" >&2; exit 1; }
awk '/^function \$__pion_mg_imm/,/^}/' "$TMP_DIR/rel.ssa" | grep -q 'loaduw \$pion_mt_flag' ||
  { echo "FAIL: \$__pion_mg_imm must test pion_mt_flag" >&2; exit 1; }
PION_CACHE_DIR="$CAS_DIR" "$PIONC" build --release --target wasm32 --emit-ssa "$TMP_DIR/w.ssa" \
  -o "$TMP_DIR/w.wasm" "$SRC"
if grep -q '__pion_mg_imm' "$TMP_DIR/w.ssa"; then
  echo "FAIL: Wasm32 (one thread) must not emit \$__pion_mg_imm" >&2
  exit 1
fi
echo "  release SSA: 5 mutable globals via \$__pion_mg_imm, 4 roots immortalized; Wasm32 without helper"

env -u PION_RT_LIB PION_CACHE_DIR="$CAS_DIR" "$PIONC" run --profile=rc --profile-out "$TMP_DIR/rc.json" "$SRC" >/dev/null
RC_LINE="$(python3 -c '
import json, sys
rc = json.load(open(sys.argv[1]))["rc"]
print("%d %d %d" % (rc["atomic_inc"], rc["atomic_dec"], rc["destroy"]))' "$TMP_DIR/rc.json")"
[ "$RC_LINE" = "16 32 59960" ] || {
  echo "FAIL: --profile=rc atomic_inc/atomic_dec/destroy '$RC_LINE' (expected '16 32 59960')" >&2
  exit 1
}
echo "  --profile=rc: atomic_inc=16 atomic_dec=32 destroy=59960"

# Sanitizer runtimes: reuse the gate's prebuilt archives (built by the same
# compiler), else build them here; only an unsupported sanitizer may skip.
san_lib() {
  PRE="$2"
  if [ -n "$PRE" ] && [ -s "$PRE" ] &&
    { [ ! -f "$PRE.cc" ] || [ "$(cat "$PRE.cc")" = "$CC_BIN" ]; }; then
    cp "$PRE" "$TMP_DIR/libpionrt_$1.a"
    return 0
  fi
  SAN_RC=0
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$1" "$TMP_DIR/libpionrt_$1.a" || SAN_RC=$?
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
for KIND in address thread; do
  if [ "$KIND" = address ] && [ "$HAVE_ASAN" = 0 ]; then continue; fi
  if [ "$KIND" = thread ] && [ "$HAVE_TSAN" = 0 ]; then continue; fi
  "$CC_BIN" "-fsanitize=$KIND" "$TMP_DIR/rel.o" "$TMP_DIR/libpionrt_$KIND.a" -lm -lpthread \
    -o "$TMP_DIR/rel_$KIND" || { echo "FAIL: $KIND link failed" >&2; exit 1; }
  SAN_OUT="$(ASAN_OPTIONS=halt_on_error=1:detect_leaks=$LSAN TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/rel_$KIND")" ||
    { echo "FAIL: -fsanitize=$KIND run failed" >&2; exit 1; }
  [ "$SAN_OUT" = "$EXPECTED" ] || { echo "FAIL: -fsanitize=$KIND output '$SAN_OUT'" >&2; exit 1; }
  echo "  -fsanitize=$KIND: OK"
done

echo "=== [2/4] package initialized after host pion_enter_mt(): mutable globals immortalized ==="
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
PION_CACHE_DIR="$CAS_DIR/late" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/late.o" \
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
    "$TMP_DIR/libpionrt_thread.a" -lm -lpthread -o "$TMP_DIR/late_tsan"
  TSAN_OUT="$(TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/late_tsan")" ||
    { echo "FAIL: late host under TSan" >&2; exit 1; }
  [ "$TSAN_OUT" = "$LATE_OUT" ] || { echo "FAIL: TSan output '$TSAN_OUT'" >&2; exit 1; }
  echo "  TSan: OK"
fi
echo "=== [3/4] single-threaded warm-up, then host pion_enter_mt(): Send / read-only tables stay frozen ==="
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
PION_CACHE_DIR="$CAS_DIR/warm" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/warm.o" \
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
    "$TMP_DIR/libpionrt_thread.a" -lm -lpthread -o "$TMP_DIR/warm_tsan"
  TSAN_OUT="$(TSAN_OPTIONS=halt_on_error=1 "$TMP_DIR/warm_tsan")" ||
    { echo "FAIL: warm host under TSan" >&2; exit 1; }
  [ "$TSAN_OUT" = "$WARM_OUT" ] || { echo "FAIL: TSan output '$TSAN_OUT'" >&2; exit 1; }
  echo "  TSan: OK"
fi
echo "=== [4/4] host thread touching a single-threaded mutable global after pion_enter_mt() aborts ==="
cat > "$TMP_DIR/owned.pion" <<'PION'
struct State {
  mut hits : Int
  name : String
}

let STATE : State = State::{ hits: 0, name: "state_" + (7).to_string() }

pub extern "C" fn ffi_state_len() -> Int = "pion_mgo_state_len" {
  STATE.hits = STATE.hits + 1
  STATE.name.length()
}

pub extern "C" fn ffi_state_touch() -> Int = "pion_mgo_state_touch" {
  let held = [STATE.name, STATE.name]
  held.length() + held[0].length()
}
PION
PION_CACHE_DIR="$CAS_DIR/owned" "$PIONC" build --release --no-main --emit-obj "$TMP_DIR/owned.o" \
  --emit-ssa "$TMP_DIR/owned.ssa" "$TMP_DIR/owned.pion"
[ "$(grep -c 'call \$__pion_mg_imm(l ' "$TMP_DIR/owned.ssa")" = 1 ] ||
  { echo "FAIL: STATE must be published via \$__pion_mg_imm" >&2; exit 1; }
cat > "$TMP_DIR/owned_host.c" <<'EOF'
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include "pion_rt.h"

extern int32_t pion_mgo_state_len(void);
extern int32_t pion_mgo_state_touch(void);

static int32_t g_touch[2];

static void *host_thread(void *p) {
    (void)p;
    g_touch[0] = pion_mgo_state_touch();
    g_touch[1] = pion_mgo_state_touch();
    return NULL;
}

int main(void) {
    /* Single-threaded warm-up: STATE and its name belong to tid 1. */
    if (pion_mgo_state_len() != 7) return 1;
    pion_enter_mt();
    pthread_t th;
    if (pthread_create(&th, NULL, host_thread, NULL) != 0) return 1;
    pthread_join(th, NULL);
    /* Reached only if the foreign retains went through. */
    printf("SURVIVED touch=%d,%d len=%d\n", g_touch[0], g_touch[1], pion_mgo_state_len());
    return 0;
}
EOF
# expect_rc_owner <label> <binary> [env...]: non-zero exit, the abort message
# on stderr, and no sanitizer report.
expect_rc_owner() {
  LABEL="$1"
  BIN="$2"
  shift 2
  RC=0
  env "$@" "$BIN" >"$TMP_DIR/owned.out" 2>"$TMP_DIR/owned.err" || RC=$?
  if [ "$RC" -eq 0 ] || ! grep -q 'rc on non-owning thread' "$TMP_DIR/owned.err" ||
    grep -q 'Sanitizer' "$TMP_DIR/owned.err"; then
    echo "FAIL: $LABEL: a foreign retain of a tid-1 object must abort (exit $RC)" >&2
    cat "$TMP_DIR/owned.out" "$TMP_DIR/owned.err" >&2
    exit 1
  fi
  echo "  $LABEL: aborted (exit $RC): $(grep -m1 'rc on non-owning thread' "$TMP_DIR/owned.err")"
}
"$CC_BIN" -O2 -I"$ROOT_DIR/runtime" "$TMP_DIR/owned_host.c" "$TMP_DIR/owned.o" "$RT_NATIVE" \
  -lm -lpthread -o "$TMP_DIR/owned_host"
expect_rc_owner native "$TMP_DIR/owned_host"
for KIND in address thread; do
  if [ "$KIND" = address ] && [ "$HAVE_ASAN" = 0 ]; then continue; fi
  if [ "$KIND" = thread ] && [ "$HAVE_TSAN" = 0 ]; then continue; fi
  "$CC_BIN" -O1 -g "-fsanitize=$KIND" -I"$ROOT_DIR/runtime" "$TMP_DIR/owned_host.c" "$TMP_DIR/owned.o" \
    "$TMP_DIR/libpionrt_$KIND.a" -lm -lpthread -o "$TMP_DIR/owned_$KIND"
  expect_rc_owner "-fsanitize=$KIND" "$TMP_DIR/owned_$KIND" \
    ASAN_OPTIONS=halt_on_error=1:detect_leaks=0 TSAN_OPTIONS=halt_on_error=1
done
echo "[PASS] mut_global_mt_owned"
