#!/bin/sh
# End-to-end verification for borrowed indexed projections as comparison operands:
#   1. Positive SSA checks (release): `self.nodes[i].owner == Some(by)` parent walk,
#      `self.nodes[a].name == self.nodes[b].name`, `self.rows[r].cells[c].text == s`
#      and `self.nodes[a].owner == Some(self.nodes[b].id)` emit 0 pion_rc_inc/dec.
#   2. Adversarial soundness (must NOT produce UAF or leak under ASan/LSan):
#      - the other operand calls code that clears the array / replaces the element /
#        reassigns the field holding the array;
#      - the index expression assigns;
#      - `is` / `match` bindings out of a borrowed element field, array cleared before use;
#      - `Some(<call result>)` (owned option released) and non-niche `Option[Int]`;
#      - flat POD struct elements;
#      - a struct spread base `..h.a[0].b[call()]` whose index call frees the outer array.
#      - an owned call-free intermediate container (`[Cell::{...}][0].text == s`),
#        a monomorphized generic projection, a closure call with a borrowed `Some(x)`
#        (pinned through the `Some`) and a later `move x`, and a local closure named
#        `Some` shadowing the builtin constructor.
#   3. Runs under dev, `--release`, ASan/LSan, `--profile=alloc,rc --retained`
#      (zero leaked objects) and Wasm32 (identical output).
#
# Usage: sh tests/e2e/p144_cmp_index_proj_borrow/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
SRC="$ROOT_DIR/tests/e2e/p144_cmp_index_proj_borrow/p144.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="p144_ok:31:2047:15"

echo "=== E2E: p144_cmp_index_proj_borrow ==="

# 1. Dev + release, and release SSA invariants.
"$PIONC" build -o "$TMP_DIR/p144_dev" "$SRC"
"$PIONC" build --release -o "$TMP_DIR/p144_rel" "$SRC"
PION_PIR=0 "$PIONC" build --release --emit-ssa "$TMP_DIR/p144_rel.ssa" "$SRC"

python3 - "$TMP_DIR/p144_rel.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
funcs = re.split(r'\n(?=export function |function )', ssa)
def get_fn(substr):
    for f in funcs:
        hdr = f.splitlines()[0] if f.splitlines() else ""
        if substr in hdr:
            return f
    raise AssertionError(f"missing function {substr}")

for name in ["Tree__owned_by", "Tree__same_name", "Tree__cell_is", "Tree__owner_is_id_of"]:
    body = get_fn(name)
    assert "$pion_rc_inc" not in body, f"{name} must have 0 rc_inc:\n{body}"
    assert "$pion_rc_dec" not in body, f"{name} must have 0 rc_dec:\n{body}"
PY

DEV_OUT="$("$TMP_DIR/p144_dev")"
REL_OUT="$("$TMP_DIR/p144_rel")"
echo "p144_cmp_index_proj_borrow -> dev=$DEV_OUT release=$REL_OUT"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: unexpected dev output ($DEV_OUT)" >&2; exit 1; }
[ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: unexpected release output ($REL_OUT)" >&2; exit 1; }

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
  "$PIONC" build --release --emit-obj "$TMP_DIR/p144.o" "$SRC"
  "$CC_BIN" -fsanitize=address "$TMP_DIR/p144.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/p144_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/p144_asan")"
  [ "$ASAN_OUT" = "$EXPECTED" ] || { echo "FAIL: asan mismatch ($ASAN_OUT)" >&2; exit 1; }
  echo "p144_cmp_index_proj_borrow ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "p144_cmp_index_proj_borrow ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 2b. Zero leaked objects via --profile=alloc,rc --retained.
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  PROF_JSON="$(env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$SRC")"
  printf '%s' "$PROF_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
assert m["inuse_bytes"] == 0 and m["inuse_count"] == 0, f"expected no live objects, got {m}"
print("p144_cmp_index_proj_borrow profile=alloc,rc: OK (inuse=0)")
'
else
  echo "p144_cmp_index_proj_borrow profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 3. Wasm32 parity.
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/p144.wasm" "$SRC"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/p144.wasm")"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 mismatch ($WASM_OUT)" >&2; exit 1; }
  echo "p144_cmp_index_proj_borrow Wasm32: OK"
else
  echo "p144_cmp_index_proj_borrow Wasm32: SKIP (no node)"
fi

echo "[PASS] E2E p144_cmp_index_proj_borrow"
