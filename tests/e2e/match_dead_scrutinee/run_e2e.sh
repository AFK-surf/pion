#!/bin/sh
# E2E: dead match/`?` scrutinees drop immediately after `LSMatch` falls through,
# so `Bytes::take_imm()` steals the backing buffer with 0 extra copies across
# heap-boxed Result, 2-word sret Result, wide sret Result, sret tuple, Pattern 3,
# and named dead locals, while preserving loop-outer and named Strong semantics.
#
# Usage: sh tests/e2e/match_dead_scrutinee/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
SRC="$HERE/main.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"
WANT="4194460,4194460,4194460,4194460,4194460,4194460,4194460,4194460,4194460,8388608,12582912,4194460,4194460,4194461,true,true,true,false,true,12582912,1066,1066,1066,1066,1066,1066,1066,1066,1066,1066"

echo "=== E2E: match_dead_scrutinee ==="
"$PIONC" build -o "$TMP_DIR/dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/rel" "$SRC"
for m in dev rel; do
  OUT="$("$TMP_DIR/$m")"
  [ "$OUT" = "$WANT" ] || { echo "FAIL: $m output ($OUT != $WANT)" >&2; exit 1; }
done
echo "match_dead_scrutinee dev/release: OK"

# Deterministic zero-copy check via --profile=alloc (15 x 4 MiB = 62,914,560 B, 0 copies;
# the 64 B f_wa_* and f_oa_* buffers stay outside backing allocs).
PROF_RT="${PION_RT_PROF_LIB:-${PION_PROF_RT_LIB:-}}"
if [ -n "$PROF_RT" ] && [ -f "$PROF_RT" ]; then
  env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_RT" "$PIONC" run --profile=alloc --sample-rate 1 --profile-out "$TMP_DIR/prof.json" --json "$SRC" >/dev/null
  python3 -S - "$TMP_DIR/prof.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
b = d["backing"]
m = d["managed"]
want_allocs = 15
want_bytes = want_allocs * 4 * 1024 * 1024
if b["alloc_count"] != want_allocs:
    sys.exit(f"expected {want_allocs} backing allocs (0 take_imm copies), got {b}")
if b["alloc_bytes"] != want_bytes:
    sys.exit(f"expected {want_bytes} backing bytes, got {b}")
if b["inuse_bytes"] != 0 or m["inuse_count"] != 0:
    sys.exit(f"leak detected: backing={b} managed={m}")
print(f"match_dead_scrutinee zero-copy profile: OK (backing={b['alloc_count']} allocs / {b['alloc_bytes']} B, inuse=0)")
PYEOF
elif [ -n "${GITHUB_ACTIONS:-}" ]; then
  echo "FAIL: PION_RT_PROF_LIB is missing in CI" >&2
  exit 1
else
  echo "match_dead_scrutinee profile: SKIP (no PION_RT_PROF_LIB)"
fi

ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
  if [ "$UNAME_S" = "Darwin" ]; then
    ASAN_OPTS="detect_leaks=0:halt_on_error=1:max_free_fill_size=65536:free_fill_byte=221"
  else
    ASAN_OPTS="detect_leaks=1:halt_on_error=1:max_free_fill_size=65536:free_fill_byte=221:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
  fi
  for m in "" --release; do
    "$PIONC" build $m --emit-obj "$TMP_DIR/mds.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/mds.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/mds_asan"
    OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/mds_asan")"
    [ "$OUT" = "$WANT" ] || { echo "FAIL: asan ${m:-dev} output ($OUT != $WANT)" >&2; exit 1; }
    echo "match_dead_scrutinee ASan/LSan ${m:-dev}: OK"
  done
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "match_dead_scrutinee ASan/LSan: SKIP (no ASan runtime)"
fi
