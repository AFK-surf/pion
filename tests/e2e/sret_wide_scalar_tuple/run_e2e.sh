#!/bin/sh
# E2E: wide sret. `Result[(A, B[, C]), E]` / null-niche `Option[(A, B[, C])]` of non-RC words
# return through a `(1 + n)`-word `%__sret` buffer (`+0` tag, `Ok` / `Some` elements at
# `+8 + 8 * i`, the `Err` payload at `+8`): sret callees box no tuple, non-escaping call sites
# match the buffer in place (`?`, `let (a, b) = f()?`, `Ok((a, b))`, `is Some((x, y))`), a
# `let mut pick : Option[(Int64, Int)]` rebound in a loop allocates nothing, escaping values
# keep their boxes, and every mode prints the same output with 0 leaks: Native dev/release,
# ASan/LSan dev/release, Wasm32 dev/release, plus a guard page under a boxed `Err`.
#
# Usage: sh tests/e2e/sret_wide_scalar_tuple/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
SRC="$HERE/twide.pion"
REPRO="$HERE/repro.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
CC_BIN="${CC:-cc}"

echo "=== E2E: sret_wide_scalar_tuple ==="
fn_body() {
  awk -v f="\$pion_fn_$1(" 'index($0, "function ") && index($0, f) { on = 1 } on { print } on && $0 == "}" { exit }' "$2"
}
"$PIONC" build --emit-ssa "$TMP_DIR/dev.ssa" -o "$TMP_DIR/dev" "$SRC"
# Wide callees write the tag and the elements into `%__sret` and box no tuple.
for f in read_varint decode_varint pick_min deep sum_varints two; do
  BODY="$(fn_body "$f" "$TMP_DIR/dev.ssa")"
  [ -n "$BODY" ] || { echo "FAIL: missing $f in dev SSA" >&2; exit 1; }
  printf '%s\n' "$BODY" | head -1 | grep -q '%__sret' || { echo "FAIL: $f must return through %__sret" >&2; exit 1; }
  if printf '%s\n' "$BODY" | grep -Eq 'pion_alloc|pion_box'; then
    echo "FAIL: $f must not allocate (wide sret)" >&2
    exit 1
  fi
done
# `Ok((value, offset + width))` stores its two elements at `+8` / `+16`.
fn_body read_varint "$TMP_DIR/dev.ssa" | grep -q 'add %__sret, 16' || { echo "FAIL: read_varint must store its second element at %__sret + 16" >&2; exit 1; }
# Escaping call sites box the tuple only on the `Ok` path, reading `+8` alone for `Err`.
fn_body main "$TMP_DIR/dev.ssa" | grep -q '@sret_wel' || { echo "FAIL: main must box escaping wide results by tag" >&2; exit 1; }
"$PIONC" build --release -o "$TMP_DIR/rel" "$SRC"
OUT="$("$TMP_DIR/dev")"
[ "$OUT" = "$("$TMP_DIR/rel")" ] || { echo "FAIL: dev/release outputs differ" >&2; exit 1; }
[ "$OUT" = "$(cat "$HERE/expected.txt")" ] || { echo "FAIL: output differs from expected.txt:" >&2; printf '%s\n' "$OUT" >&2; exit 1; }
echo "sret_wide_scalar_tuple dev/release: OK"

# `read_varint` through `?` and a `probe_alarm` loop: `wide` and `flat` agree, `wide` allocates
# nothing per iteration.
"$PIONC" build --release -o "$TMP_DIR/repro" "$REPRO"
for n in 0 1 1000 4097; do
  A="$("$TMP_DIR/repro" wide "$n")"
  B="$("$TMP_DIR/repro" flat "$n")"
  [ "$A" = "$B" ] || { echo "FAIL: repro n=$n wide ($A) != flat ($B)" >&2; exit 1; }
done
if [ -n "${PION_RT_PROF_LIB:-}" ] && [ -f "${PION_RT_PROF_LIB:-}" ]; then
  for n in 1000 3000; do
    env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --sample-rate 1 --profile-out "$TMP_DIR/p$n.json" "$REPRO" wide "$n" > /dev/null
  done
  python3 -S - "$TMP_DIR/p1000.json" "$TMP_DIR/p3000.json" <<'PY'
import json, sys
a, b = (json.load(open(p))["managed"] for p in sys.argv[1:3])
if a["alloc_count"] != b["alloc_count"] or a["inuse_count"] != 0 or b["inuse_count"] != 0:
    sys.exit("FAIL: repro wide allocates per iteration or leaks: %r vs %r" % (a, b))
print("repro wide profile=alloc: OK (%d allocations for 1000 and 3000 iterations)" % a["alloc_count"])
PY
else
  echo "repro wide profile=alloc: SKIP (no libpionrt_prof.a)"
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
    [ "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/r_asan" wide 300)" = "$("$TMP_DIR/repro" flat 300)" ] || { echo "FAIL: asan ${m:-dev} repro" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple ASan/LSan dev/release: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
fi

# Guard page: a boxed `Err` ending a page before a `PROT_NONE` page, copied into a wide
# `%__sret` (`Err` reads `+8` only) and matched.
"$CC_BIN" -std=c11 -O2 -Wall -Wextra -Werror -c "$HERE/guard_helper.c" -o "$TMP_DIR/guard_helper.o"
cat > "$TMP_DIR/cc-guard" <<WRAP
#!/bin/sh
for arg in "\$@"; do
  case "\$arg" in
    -c|-S|-E) exec "$CC_BIN" "\$@" ;;
  esac
done
exec "$CC_BIN" "\$@" "$TMP_DIR/guard_helper.o"
WRAP
chmod +x "$TMP_DIR/cc-guard"
for m in "" --release; do
  CC="$TMP_DIR/cc-guard" PION_CACHE_DIR="$TMP_DIR/cas_guard" "$PIONC" build $m -o "$TMP_DIR/guard" "$HERE/guard.pion"
  G="$("$TMP_DIR/guard")"
  [ "$G" = "wide guard ok a=77 b=1200" ] || { echo "FAIL: guard page ${m:-dev}: '$G'" >&2; exit 1; }
done
echo "sret_wide_scalar_tuple guard page dev/release: OK"

if command -v node >/dev/null 2>&1; then
  for m in "" --release; do
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/t.wasm" "$SRC"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/t.wasm")" = "$OUT" ] || { echo "FAIL: wasm32 ${m:-dev} output" >&2; exit 1; }
    "$PIONC" build $m --target wasm32 -o "$TMP_DIR/r.wasm" "$REPRO"
    [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/r.wasm" wide 777)" = "$("$TMP_DIR/repro" flat 777)" ] || { echo "FAIL: wasm32 ${m:-dev} repro" >&2; exit 1; }
  done
  echo "sret_wide_scalar_tuple Wasm32 dev/release: OK"
else
  echo "sret_wide_scalar_tuple Wasm32: SKIP (no node)"
fi
echo "[PASS] sret_wide_scalar_tuple"
