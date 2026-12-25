#!/bin/sh
# End-to-end verification for `match obj.mut_field` anchored at an immutable root
# (`bo_match_mut_field_anchor`) and for `mut`-field call arguments beside plain
# `mut` locals (`bo_mut_args_plain_locals`):
#   1. `hot.pion` (the `PacketKeys::mask_ok` shapes): the dev SSA of `hot_m`,
#      `hot_f` and `hot_w` (and of the cross-package `hot`) holds no
#      `pion_rc_inc` / `pion_rc_dec`, `--profile=rc` counts no increment in the
#      loop, exact checksums.
#   2. Adversarial matrix (`adversarial.pion`, `xpkg/`): arms and callees that may
#      release the field keep the pin; exact checksum on dev, `--release` and
#      Wasm32, no use-after-free or leak under ASan/LSan (fail closed when
#      PION_REQUIRE_SANITIZERS=1).
#
# Usage: sh tests/e2e/rc_match_mut_field/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
DIR="$ROOT_DIR/tests/e2e/rc_match_mut_field"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="rc_match_mut_field ok:83519"
XEXPECTED="rc_match_mut_field xpkg ok:21034"

echo "=== E2E: rc_match_mut_field ==="

# Counts `$pion_rc_inc(` / `$pion_rc_dec(` in the SSA bodies of the named functions.
rc_in_fns() {
  python3 -S - "$@" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8", errors="ignore").read().splitlines()
want = sys.argv[2:]
found = {}
cur = None
for ln in src:
    m = re.match(r'^(?:export\s+)?function\b.*?\$([^\s(]+)\(', ln)
    if m:
        name = m.group(1)
        cur = None
        for w in want:
            if re.search(r'_fn_' + re.escape(w) + r'$', name):
                cur = w
                found.setdefault(w, [0, 0])
        continue
    if cur is not None:
        found[cur][0] += ln.count("$pion_rc_inc(")
        found[cur][1] += ln.count("$pion_rc_dec(")
        if ln.startswith("}"):
            cur = None
bad = []
for w in want:
    if w not in found:
        bad.append(f"{w}: not found in SSA")
    elif found[w] != [0, 0]:
        bad.append(f"{w}: inc={found[w][0]} dec={found[w][1]}")
if bad:
    print("FAIL: RC traffic left in " + "; ".join(bad), file=sys.stderr)
    sys.exit(1)
print("rc_match_mut_field SSA: OK (" + ", ".join(want) + ": 0 pion_rc_inc / pion_rc_dec)")
PY
}

# 1. Zero RC on the elided paths.
HOT="$DIR/hot.pion"
"$PIONC" build --emit-ssa "$TMP_DIR/hot.ssa" -o "$TMP_DIR/hot_dev" "$HOT"
rc_in_fns "$TMP_DIR/hot.ssa" hot_m hot_f hot_w
XPKG="$DIR/xpkg/app"
"$PIONC" build --emit-ssa "$TMP_DIR/xpkg.ssa" -o "$TMP_DIR/xpkg_dev" "$XPKG"
rc_in_fns "$TMP_DIR/xpkg.ssa" hot
"$PIONC" build --release -o "$TMP_DIR/hot" "$HOT"
for M in m f w l; do
  OUT="$("$TMP_DIR/hot" "$M" 1000)"
  case "$M" in
    m) WANT="acc=735" ;;
    f) WANT="acc=734" ;;
    w) WANT="acc=1735" ;;
    *) WANT="acc=1235" ;;
  esac
  [ "$OUT" = "$WANT" ] || { echo "FAIL: hot $M checksum ($OUT, expected $WANT)" >&2; exit 1; }
  [ "$("$TMP_DIR/hot_dev" "$M" 1000)" = "$WANT" ] || { echo "FAIL: hot $M dev checksum" >&2; exit 1; }
done
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  for M in m f w l; do
    for N in 1000 2000; do
      env -u PION_RT_LIB "$PIONC" run --profile=rc --profile-out "$TMP_DIR/prof_${M}_$N.json" "$HOT" -- "$M" "$N" >/dev/null
    done
    python3 -S - "$TMP_DIR/prof_${M}_1000.json" "$TMP_DIR/prof_${M}_2000.json" "$M" <<'PY'
import json, sys
a = json.load(open(sys.argv[1]))["rc"]
b = json.load(open(sys.argv[2]))["rc"]
# Doubling the trip count adds no increment: the loop body runs RC-free, but
# for mode l's own `let mut mask = self.mask` (one per iteration).
per = 1 if sys.argv[3] == "l" else 0
assert b["inc"] - a["inc"] == 1000 * per, f"mode {sys.argv[3]}: expected {per} increment(s) per iteration: n=1000 {a}, n=2000 {b}"
print(f"rc_match_mut_field --profile=rc {sys.argv[3]}: OK ({per} inc per iteration; total inc={a['inc']} at n=1000, {b['inc']} at n=2000)")
PY
  done
else
  echo "rc_match_mut_field --profile=rc: SKIP (no libpionrt_prof.a)"
fi

# 2. Adversarial matrix: dev + release.
SRC="$DIR/adversarial.pion"
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG -o "$TMP_DIR/adv_$MODE" "$SRC"
  OUT="$("$TMP_DIR/adv_$MODE")"
  [ "$OUT" = "$EXPECTED" ] || { echo "FAIL: $MODE output ($OUT, expected $EXPECTED)" >&2; exit 1; }
  "$PIONC" build $FLAG -o "$TMP_DIR/xpkg_$MODE" "$XPKG"
  XOUT="$("$TMP_DIR/xpkg_$MODE")"
  [ "$XOUT" = "$XEXPECTED" ] || { echo "FAIL: xpkg $MODE output ($XOUT, expected $XEXPECTED)" >&2; exit 1; }
done
echo "rc_match_mut_field dev + release: OK"

# 2b. ASan/LSan.
CC_BIN="${CC:-cc}"
if [ "$(uname -s 2>/dev/null || echo unknown)" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG --emit-obj "$TMP_DIR/adv_$MODE.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/adv_$MODE.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/adv_asan_$MODE"
    ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/adv_asan_$MODE")"
    [ "$ASAN_OUT" = "$EXPECTED" ] || { echo "FAIL: asan $MODE mismatch ($ASAN_OUT, expected $EXPECTED)" >&2; exit 1; }
    "$PIONC" build $FLAG --emit-obj "$TMP_DIR/hot_$MODE.o" "$HOT"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/hot_$MODE.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/hot_asan_$MODE"
    for M in m f w l; do
      ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/hot_asan_$MODE" "$M" 100)"
      [ "$ASAN_OUT" = "$("$TMP_DIR/hot" "$M" 100)" ] || { echo "FAIL: hot asan $MODE $M mismatch ($ASAN_OUT)" >&2; exit 1; }
    done
    XA="$TMP_DIR/libxpkg_$MODE.a"
    "$PIONC" build $FLAG --emit-staticlib "$XA" "$XPKG"
    "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$XA" -Wl,--no-whole-archive "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/xpkg_asan_$MODE" 2>/dev/null \
      || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$XA" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/xpkg_asan_$MODE"
    ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/xpkg_asan_$MODE")"
    [ "$ASAN_OUT" = "$XEXPECTED" ] || { echo "FAIL: xpkg asan $MODE mismatch ($ASAN_OUT, expected $XEXPECTED)" >&2; exit 1; }
  done
  echo "rc_match_mut_field ASan/LSan (dev + release): OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "rc_match_mut_field ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 2c. Wasm32 parity.
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/adv.wasm" "$SRC"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/adv.wasm")"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT, expected $EXPECTED)" >&2; exit 1; }
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/xpkg.wasm" "$XPKG"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xpkg.wasm")"
  [ "$WASM_OUT" = "$XEXPECTED" ] || { echo "FAIL: xpkg wasm32 mismatch ($WASM_OUT, expected $XEXPECTED)" >&2; exit 1; }
  echo "rc_match_mut_field Wasm32: OK"
else
  echo "rc_match_mut_field Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E rc_match_mut_field"
