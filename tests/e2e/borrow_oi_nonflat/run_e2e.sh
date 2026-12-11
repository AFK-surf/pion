#!/bin/sh
# End-to-end verification for same-file PIR non-flat RC array-element borrowing (`borrow_oi.pion`):
#   1. Exact checksum verification across dev, `--release`, and mono (`--emit-ssa`).
#   2. Adversarial soundness under ASan/LSan (must NOT produce UAF or leak; fail closed when
#      PION_REQUIRE_SANITIZERS=1).
#   3. Zero leaked objects via `--profile=alloc,rc --retained` (6 retained top-level global objects / 240 B (`EVIL`/`TL_BOX` negative fixtures), 0 leaked).
#   4. Wasm32 parity (identical checksum).
#
# Usage: sh tests/e2e/borrow_oi_nonflat/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
SRC="$ROOT_DIR/tests/e2e/borrow_oi_nonflat/borrow_oi_nonflat.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="borrow_oi_nonflat ok:-1954573791"

echo "=== E2E: borrow_oi_nonflat ==="

# 1. Dev + release + mono builds.
"$PIONC" build -o "$TMP_DIR/boi_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/boi_rel" "$SRC"
"$PIONC" build --release --emit-ssa "$TMP_DIR/boi.ssa" -o "$TMP_DIR/boi_mono" "$SRC"

DEV_OUT="$("$TMP_DIR/boi_dev")"
REL_OUT="$("$TMP_DIR/boi_rel")"
MONO_OUT="$("$TMP_DIR/boi_mono")"
echo "borrow_oi_nonflat -> dev=$DEV_OUT release=$REL_OUT mono=$MONO_OUT"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: unexpected dev output ($DEV_OUT, expected $EXPECTED)" >&2; exit 1; }
[ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: unexpected release output ($REL_OUT, expected $EXPECTED)" >&2; exit 1; }
[ "$MONO_OUT" = "$EXPECTED" ] || { echo "FAIL: unexpected mono output ($MONO_OUT, expected $EXPECTED)" >&2; exit 1; }

# 2. ASan/LSan (fail closed when PION_REQUIRE_SANITIZERS=1).
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$PIONC" build --release --emit-obj "$TMP_DIR/boi.o" "$SRC"
  "$CC_BIN" -fsanitize=address "$TMP_DIR/boi.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/boi_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/boi_asan")"
  [ "$ASAN_OUT" = "$EXPECTED" ] || { echo "FAIL: asan mismatch ($ASAN_OUT, expected $EXPECTED)" >&2; exit 1; }
  echo "borrow_oi_nonflat ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "borrow_oi_nonflat ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 2b. Zero leaked objects via --profile=alloc,rc --retained.
# Note: `borrow_oi_nonflat.pion` declares 2 top-level mutable globals (`EVIL`, `TL_BOX`)
# required by the `impl Eq` and `#thread_local` negative cases, accounting for 6 immortal
# global allocations (identical with borrow_oi OFF vs ON); any leak increases `inuse_count`.
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$(env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$SRC")"
  printf '%s' "$PROF_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
assert m["inuse_count"] == 6, f"expected only the 6 immortal top-level global objects, got {m}"
print("borrow_oi_nonflat profile=alloc,rc: OK (inuse_count=%d, inuse_bytes=%d)" % (m["inuse_count"], m["inuse_bytes"]))
'
else
  echo "borrow_oi_nonflat profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 3. Wasm32 parity.
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/boi.wasm" "$SRC"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/boi.wasm")"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT, expected $EXPECTED)" >&2; exit 1; }
  echo "borrow_oi_nonflat Wasm32: OK"
else
  echo "borrow_oi_nonflat Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E borrow_oi_nonflat"
