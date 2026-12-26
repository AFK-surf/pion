#!/bin/sh
# Cross-package transitive agg noescape (`#feff` package-wide masks) + flat `Array.insert`:
# 1. `dep::address(dep::Key::fill(..), ..)` passes three sret `val struct` temporaries to a
#    callee that hands them two calls down to private readers: the app SSA keeps them on the
#    stack, and `--profile=alloc` counts no `alloc:val_struct` for the 1,000-call loop or for
#    `set_insert(out, Key::{ .. })` (flat `Array.insert` copies the slots).
# 2. `Router::receive`, a cross-package method over 16 statements, hands its key to a long
#    private method that builds an inline enum payload (`Action::Send`) and a flat array
#    literal: the typed PIR mask of the `.pionstub` keeps all 1,000 keys on the stack.
# 3. Negatives (escape into a heap struct, a returned closure, a non-flat array element, a
#    local closure shadowing the private reader, a function-typed package constant named
#    like a package reader, `Some(..)` / `Ok(..)` next to a package `fn Some` / `fn Ok`,
#    long methods storing the key in a heap struct, a kept closure, through mutual
#    recursion, or returning it in `Some`)
#    stay heap values and are read after the calls return: same output in dev, --release,
#    ASan+LSan and Wasm32 dev / --release.
set -eu
. "$(dirname -- "$0")/../lib.sh"
unset PION_TARGET || true

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/xpkg_transitive_noescape"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
APP="$DIR/ws/app"
EXPECT="xtn h=735376 n=200 ks=71420 r=5969 neg=2748926567846914797"

check() {
  if [ "$2" != "$EXPECT" ]; then
    echo "FAIL: xpkg_transitive_noescape $1: got '$2', expected '$EXPECT'" >&2
    exit 1
  fi
  echo "xpkg_transitive_noescape $1 ok"
}

PION_KEEP_NATIVE_SSA=1 PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" build --release -o "$TMP_DIR/rel" "$APP"
check "native release" "$("$TMP_DIR/rel")"
APP_SSA=$(grep -l "_fn_main(" "$CAS_DIR"/rel/ssa/*.ssa | head -n 1)
test -n "$APP_SSA"
python3 -S - "$APP_SSA" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
m = re.search(r"function [^\n]*_fn_main\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert m, "main not found"
body = m.group(1)
fills = re.findall(r"call \$\S*Key__fill\((l [^,]+),", body)
heap = [a for a in fills if re.search(re.escape(a[2:]) + r" =l call \$pion_alloc_", body)]
# Since pionc-v0.47, Router::maybe, trap_some and trap_ok copy the four-field POD val struct
# into wide %__sret (no longer inlined so ret_copy noescape stays sound). Their Key::fill calls
# reuse the stack slot while app boxes the returned values; only eight escaping cases and
# Router::new pass a heap box to Key::fill (never a null slot since pionc-v0.50).
assert len(fills) >= 13 and len(heap) == 9, "Key::fill sret args %s:\n%s" % (fills, body)
assert "_fn_address(" in body, "address call not found:\n" + body
print("xpkg_transitive_noescape SSA: %d Key::fill calls, %d heap sret (negatives only)" % (len(fills), len(heap)))
PY
PION_CACHE_DIR="$CAS_DIR/dev" "$PIONC" build -o "$TMP_DIR/dev" "$APP"
check "native dev" "$("$TMP_DIR/dev")"

PROF_LIB="${PION_RT_PROF_LIB:-$ROOT_DIR/out/libpionrt_prof.a}"
if [ -s "$PROF_LIB" ]; then
  env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" PION_CACHE_DIR="$CAS_DIR/prof" \
    "$PIONC" run --profile=alloc,rc --profile-out "$TMP_DIR/p.json" "$APP" > "$TMP_DIR/p.out"
  check "native profile" "$(head -n 1 "$TMP_DIR/p.out")"
  python3 -S - "$TMP_DIR/p.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
m = d["managed"]
reasons = {r["reason"]: r["count"] for r in d.get("alloc_reasons", [])}
vs = reasons.get("alloc:val_struct", 0)
# 8 rounds x (wrap + later + stash + shadowed + poison + trap_some + trap_ok + keep +
# Router::later + ping + maybe) escaping keys + 8 non-flat `Wide` elements + the router's
# own key; the 3,000 `address` keys, the 1,000 `receive` keys and the 200 `sorted_keys`
# literals box nothing.
assert vs == 97, "expected exactly 97 alloc:val_struct (the escaping negatives), got %d: %s" % (vs, reasons)
assert m["inuse_count"] == 0 and m["alloc_count"] == m["free_count"], "leak: %s" % m
print("xpkg_transitive_noescape profile: alloc:val_struct=%d (negatives only), %d allocs, inuse=0 ok" % (vs, m["alloc_count"]))
PY
else
  echo "NOTE: no libpionrt_prof.a; skipping --profile=alloc,rc"
fi

if command -v node >/dev/null 2>&1; then
  for MODE in "" --release; do
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/app.wasm" "$APP"
    check "wasm32 ${MODE:-dev}" "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app.wasm")"
  done
else
  echo "NOTE: node unavailable; skipping xpkg_transitive_noescape Wasm32"
fi

CC_BIN="${CC:-cc}"
ASAN_LIB="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-$TMP_DIR/libpionrt_asan.a}}"
if [ -s "$ASAN_LIB" ] || CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$ASAN_LIB"; then
  # LeakSanitizer is unavailable on Darwin (Apple Clang ASan aborts on detect_leaks=1).
  ASAN_OPTS="detect_leaks=1"
  if [ "$(uname -s)" = "Darwin" ]; then
    ASAN_OPTS="detect_leaks=0"
  fi
  for MODE in "" --release; do
    PION_CACHE_DIR="$CAS_DIR/asan" "$PIONC" build $MODE --emit-staticlib "$TMP_DIR/libapp.a" "$APP"
    if [ "$(uname -s)" = "Darwin" ]; then
      "$CC_BIN" -fsanitize=address -Wl,-force_load,"$TMP_DIR/libapp.a" "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/app_asan"
    else
      "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$TMP_DIR/libapp.a" -Wl,--no-whole-archive "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/app_asan"
    fi
    check "ASan/LSan ${MODE:-dev}" "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/app_asan")"
  done
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but cc -fsanitize=address is unavailable" >&2
  exit 1
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping xpkg_transitive_noescape ASan"
fi

echo "PASS: xpkg_transitive_noescape (SSA + profile + native dev/release + ASan/LSan + Wasm32 dev/release)"
