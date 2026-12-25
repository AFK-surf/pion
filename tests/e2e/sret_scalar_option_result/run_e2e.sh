#!/bin/sh
# E2E (#813): concrete boxed `Option[T]` rides the sret `Result` `(tag, payload)`
# protocol; non-escaping `Result` / `Option` locals built by branches (inlined
# callees included) and non-escaping `Map::get` results live in a stack slot.
# The issue's repro allocates nothing per iteration, sret callees allocate no box,
# escaping values (arrays, maps, closures, generics, fn values, `dyn`) keep heap
# boxes, and every mode prints the same output with 0 leaks: Native dev/release,
# ASan/LSan dev/release and Wasm32 dev/release.
# const_ok.pion: a boxed `Ok` of a `Unit`, a `Bool` or a payload-less enum constant is a
# static object, so function values returning it allocate nothing, on any thread.
# c_bool.pion: a `Bool` from C (the low 8 bits of a register, or a byte C wrote into an array)
# picks one of the two boxes.
#
# Usage: sh tests/e2e/sret_scalar_option_result/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
SRC="$HERE/t813.pion"
REPRO="$HERE/repro.pion"
CONST_OK="$HERE/const_ok.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"

echo "=== E2E: sret_scalar_option_result ==="
fn_body() {
  awk -v f="\$pion_fn_$1(" 'index($0, "function ") && index($0, f) { on = 1 } on { print } on && $0 == "}" { exit }' "$2"
}
"$PIONC" build --emit-ssa "$TMP_DIR/dev.ssa" -o "$TMP_DIR/dev" "$SRC"
for f in route stamp ratio nested depth tail_get; do
  BODY="$(fn_body "$f" "$TMP_DIR/dev.ssa")"
  [ -n "$BODY" ] || { echo "FAIL: missing $f in dev SSA" >&2; exit 1; }
  printf '%s\n' "$BODY" | head -1 | grep -q '%__sret' || { echo "FAIL: $f must return its Option through %__sret" >&2; exit 1; }
  if printf '%s\n' "$BODY" | grep -Eq 'pion_alloc|pion_box'; then
    echo "FAIL: sret $f must not box its Option" >&2
    exit 1
  fi
done
# A boxed `Option` copied into `%__sret` reads `+8` only on the `Some` path.
for f in id_opt keep_miss; do
  fn_body "$f" "$TMP_DIR/dev.ssa" | grep -q '@opt_cp' || { echo "FAIL: $f must guard the payload read of a copied Option by its tag" >&2; exit 1; }
done
for f in local_loop pair pair64_if; do
  if fn_body "$f" "$TMP_DIR/dev.ssa" | grep -Eq 'pion_alloc|pion_box'; then
    echo "FAIL: $f must keep its Result / Option / tuple on the stack" >&2
    exit 1
  fi
done
"$PIONC" build --release -o "$TMP_DIR/rel" "$SRC"
OUT="$("$TMP_DIR/dev")"
[ "$OUT" = "$("$TMP_DIR/rel")" ] || { echo "FAIL: dev/release outputs differ" >&2; exit 1; }
L1="$(printf '%s\n' "$OUT" | head -1)"
R1="$(printf '%s\n' "$L1" | sed 's/^repro=\([0-9]*\) flat=\([0-9]*\)$/\1 \2/')"
[ "${R1% *}" = "${R1#* }" ] || { echo "FAIL: repro/flat mismatch: $L1" >&2; exit 1; }
[ "$OUT" = "$(cat "$HERE/expected.txt")" ] || { echo "FAIL: output differs from expected.txt:" >&2; printf '%s\n' "$OUT" >&2; exit 1; }
echo "sret_scalar_option_result dev/release: OK"

# The issue's repro: `boxed` and `flat` agree, and `boxed` allocates nothing per iteration.
"$PIONC" build --release -o "$TMP_DIR/repro" "$REPRO"
for n in 0 1 1000 4097; do
  A="$("$TMP_DIR/repro" boxed "$n")"
  B="$("$TMP_DIR/repro" flat "$n")"
  [ "$A" = "$B" ] || { echo "FAIL: repro n=$n boxed ($A) != flat ($B)" >&2; exit 1; }
done
if [ -n "${PION_RT_PROF_LIB:-}" ] && [ -f "${PION_RT_PROF_LIB:-}" ]; then
  for n in 1000 3000; do
    env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --sample-rate 1 --profile-out "$TMP_DIR/p$n.json" "$REPRO" boxed "$n" > /dev/null
  done
  python3 -S - "$TMP_DIR/p1000.json" "$TMP_DIR/p3000.json" <<'PY'
import json, sys
a, b = (json.load(open(p))["managed"] for p in sys.argv[1:3])
if a["alloc_count"] != b["alloc_count"] or a["inuse_count"] != 0 or b["inuse_count"] != 0:
    sys.exit("FAIL: repro boxed allocates per iteration or leaks: %r vs %r" % (a, b))
print("repro boxed profile=alloc: OK (%d allocations for 1000 and 3000 iterations)" % a["alloc_count"])
PY
else
  echo "repro boxed profile=alloc: SKIP (no libpionrt_prof.a)"
fi

CONST_OUT="$(cat "$HERE/const_ok.expected.txt")"
for m in "" --release; do
  "$PIONC" build $m --emit-ssa "$TMP_DIR/c.ssa" -o "$TMP_DIR/c" "$CONST_OK"
  [ "$("$TMP_DIR/c")" = "$CONST_OUT" ] || { echo "FAIL: const_ok ${m:-dev} output" >&2; exit 1; }
  N="$(grep -c 'data \$pion_enum_b_ok_\([0-3]\|bool\)_hdr = ' "$TMP_DIR/c.ssa" || true)"
  [ "$N" = 5 ] || { echo "FAIL: const_ok ${m:-dev} must share 5 static Ok objects, found $N" >&2; exit 1; }
  # `m0005` is the box of a `Result`; the hooks' other boxes are their `Err(Stop(..))`.
  if awk '/^[a-z ]*function/ { hook = /\$pion_clo_/ } hook && /\$pion_box2_m0005\(l 0, / { bad = 1 } END { exit !bad }' "$TMP_DIR/c.ssa"; then
    echo "FAIL: const_ok ${m:-dev} still allocates an Ok" >&2
    exit 1
  fi
done
echo "const_ok dev/release: OK"

RT="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
C_BOOL_OUT="$(printf 'false false 0 false false\ntrue true 1 true true\ntrue true 1 true true\nfalse false 0 true true\ntrue true 1 true true')"
if [ -f "$RT" ]; then
  for m in "" --release; do
    "$PIONC" build $m --emit-obj "$TMP_DIR/b.o" "$HERE/c_bool.pion"
    "$CC_BIN" "$TMP_DIR/b.o" "$HERE/c_bool.c" "$RT" -lm -lpthread -o "$TMP_DIR/b"
    [ "$("$TMP_DIR/b")" = "$C_BOOL_OUT" ] || { echo "FAIL: c_bool ${m:-dev} output" >&2; exit 1; }
  done
  echo "c_bool dev/release: OK"
else
  echo "FAIL: c_bool needs the runtime archive ($RT)" >&2
  exit 1
fi

UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
if [ "$UNAME_S" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  for m in "" --release; do
    "$PIONC" build $m --emit-obj "$TMP_DIR/t.o" "$SRC"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/t.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/t_asan"
    [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/t_asan")" = "$OUT" ] || { echo "FAIL: asan ${m:-dev} output" >&2; exit 1; }
    "$PIONC" build $m --emit-obj "$TMP_DIR/r.o" "$REPRO"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/r.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/r_asan"
    "$PIONC" build $m --emit-obj "$TMP_DIR/c.o" "$CONST_OK"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/c.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/c_asan"
    [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/c_asan")" = "$CONST_OUT" ] || { echo "FAIL: asan ${m:-dev} const_ok" >&2; exit 1; }
    "$PIONC" build $m --emit-obj "$TMP_DIR/b.o" "$HERE/c_bool.pion"
    "$CC_BIN" -fsanitize=address "$TMP_DIR/b.o" "$HERE/c_bool.c" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/b_asan"
    [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/b_asan")" = "$C_BOOL_OUT" ] || { echo "FAIL: asan ${m:-dev} c_bool" >&2; exit 1; }
    [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/r_asan" boxed 300)" = "$("$TMP_DIR/repro" flat 300)" ] || { echo "FAIL: asan ${m:-dev} repro" >&2; exit 1; }
  done
  echo "sret_scalar_option_result ASan/LSan dev/release: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
fi

if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 --emit-ssa "$TMP_DIR/w.ssa" -o "$TMP_DIR/w.wasm" "$SRC"
  fn_body wrap_some "$TMP_DIR/w.ssa" | grep -q '@opt_pl' || { echo "FAIL: wasm32 wrap_some must guard the payload release of a branchy Option by its tag" >&2; exit 1; }
  for m in "" --release; do
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/t.wasm" "$SRC"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/t.wasm")" = "$OUT" ] || { echo "FAIL: wasm32 ${m:-dev} output" >&2; exit 1; }
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/c.wasm" "$CONST_OK"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/c.wasm")" = "$CONST_OUT" ] || { echo "FAIL: wasm32 ${m:-dev} const_ok" >&2; exit 1; }
  done
  echo "sret_scalar_option_result Wasm32 dev/release: OK"
else
  echo "sret_scalar_option_result Wasm32: SKIP (no node)"
fi
