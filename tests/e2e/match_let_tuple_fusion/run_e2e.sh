#!/bin/sh
# End-to-end verification for `let (a, b, ...) = match x { ... }` writing each arm's tail
# tuple straight into stack slots (`pir_emit_branch_into_tuple_slots`):
#   1. Same checksum in dev, `--release` and Wasm32.
#   2. ASan/LSan: payloads borrowed from a temporary or `mut` scrutinee that escape into the
#      tuple stay owned (no use-after-free, no leak; fail closed when PION_REQUIRE_SANITIZERS=1).
#   3. `--profile=alloc,rc --retained`: every allocation freed.
#   4. `--release --emit-ssa`: no `pion_alloc*` call left in the functions whose only heap
#      object used to be the per-arm tuple, no load from address 0 after a `Never` arm, and
#      a `hlt` after each `Never` call when every `match` arm diverges.
#
# Usage: sh tests/e2e/match_let_tuple_fusion/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
SRC="$ROOT_DIR/tests/e2e/match_let_tuple_fusion/match_let_tuple_fusion.pion"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
EXPECTED="match_let_tuple_fusion ok:-261031089992"

echo "=== E2E: match_let_tuple_fusion ==="

# 1. Dev + release (+ SSA) + Wasm32.
"$PIONC" build -o "$TMP_DIR/mlt_dev" "$SRC"
"$PIONC" build --release --emit-ssa "$TMP_DIR/mlt.ssa" -o "$TMP_DIR/mlt_rel" "$SRC"
DEV_OUT="$("$TMP_DIR/mlt_dev")"
REL_OUT="$("$TMP_DIR/mlt_rel")"
[ "$DEV_OUT" = "$EXPECTED" ] || { echo "FAIL: dev output ($DEV_OUT, expected $EXPECTED)" >&2; exit 1; }
[ "$REL_OUT" = "$EXPECTED" ] || { echo "FAIL: release output ($REL_OUT, expected $EXPECTED)" >&2; exit 1; }
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --release --target wasm32 -o "$TMP_DIR/mlt.wasm" "$SRC"
  WASM_OUT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/mlt.wasm")"
  [ "$WASM_OUT" = "$EXPECTED" ] || { echo "FAIL: wasm32 output ($WASM_OUT, expected $EXPECTED)" >&2; exit 1; }
  echo "match_let_tuple_fusion dev/release/wasm32: OK"
else
  echo "match_let_tuple_fusion dev/release: OK (wasm32 SKIP: no node)"
fi

# 2. ASan/LSan.
CC_BIN="${CC:-cc}"
if [ "$(uname -s 2>/dev/null || echo unknown)" = "Darwin" ]; then
  ASAN_OPTS="detect_leaks=0:halt_on_error=1"
else
  ASAN_OPTS="detect_leaks=1:halt_on_error=1:${PION_ASAN_FAST_OPTS:-detect_stack_use_after_return=0:fast_unwind_on_malloc=0}"
fi
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
if [ -n "$ASAN_RT" ] && [ -f "$ASAN_RT" ]; then
  "$PIONC" build --release --emit-obj "$TMP_DIR/mlt.o" "$SRC"
  "$CC_BIN" -fsanitize=address "$TMP_DIR/mlt.o" "$ASAN_RT" -lm -lpthread -o "$TMP_DIR/mlt_asan"
  ASAN_OUT="$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/mlt_asan")"
  [ "$ASAN_OUT" = "$EXPECTED" ] || { echo "FAIL: asan output ($ASAN_OUT, expected $EXPECTED)" >&2; exit 1; }
  echo "match_let_tuple_fusion ASan/LSan: OK"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan runtime archive is missing" >&2
  exit 1
else
  echo "match_let_tuple_fusion ASan/LSan: SKIP (no PION_RT_ASAN_LIB)"
fi

# 3. Every allocation freed.
if [ -f "$ROOT_DIR/out/libpionrt_prof.a" ] || [ -n "${PION_RT_PROF_LIB:-}" ]; then
  env -u PION_RT_LIB "$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$SRC" > "$TMP_DIR/prof.json"
  python3 -S - "$TMP_DIR/prof.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["managed"]
assert m["inuse_count"] == 0 and m["alloc_count"] == m["free_count"], f"leak: {m}"
print("match_let_tuple_fusion profile=alloc,rc: OK (alloc_count=%d, inuse_count=0)" % m["alloc_count"])
PY
else
  echo "match_let_tuple_fusion profile=alloc,rc: SKIP (no libpionrt_prof.a)"
fi

# 4. No per-arm tuple left on the heap.
python3 -S - "$TMP_DIR/mlt.ssa" <<'PY'
import re, sys
fns = ("ip_key", "tmp_scrut_escape", "mut_anchor_escape", "or_nested", "early_exits",
       "many_arms", "discard_and_mut", "tuple_scrut")
cur, allocs, seen = None, {}, set()
for line in open(sys.argv[1], encoding="utf-8", errors="ignore"):
    m = re.match(r"^(?:export )?function .*?\$pion_fn_([A-Za-z0-9_]+)\(", line)
    if m:
        cur = m.group(1) if m.group(1) in fns else None
        if cur:
            seen.add(cur)
        continue
    if cur and ("$pion_alloc" in line or "$pion_box" in line):
        allocs[cur] = allocs.get(cur, 0) + 1
missing = [f for f in fns if f not in seen]
assert not missing, f"functions not found in SSA (inlined or renamed?): {missing}"
assert not allocs, f"heap allocations left in fused functions: {allocs}"
body, cur = [], False
for line in open(sys.argv[1], encoding="utf-8", errors="ignore"):
    if re.match(r"^(?:export )?function .*?\$pion_fn_never_arm\(", line):
        cur = True
    elif cur and line.startswith("}"):
        break
    elif cur:
        body.append(line)
assert body, "never_arm not found in SSA"
assert not [l for l in body if re.search(r"=\w+ load\w* 0$", l.strip())], "load from address 0 in never_arm"
for fn in ("never_all",):  # an all-`Never` `if` is typed `Never` and binds zeros unfused
    lines, cur = [], False
    for line in open(sys.argv[1], encoding="utf-8", errors="ignore"):
        if re.match(r"^(?:export )?function .*?\$pion_fn_%s\(" % fn, line):
            cur = True
        elif cur and line.startswith("}"):
            break
        elif cur:
            lines.append(line.strip())
    calls = [i for i, l in enumerate(lines) if "$pion_fn_die(" in l]
    assert len(calls) == 2 and all(lines[i + 1] == "hlt" for i in calls), f"{fn}: a Never call not followed by hlt"
print("match_let_tuple_fusion SSA: OK (0 pion_alloc in %d functions)" % len(fns))
PY

echo "[PASS] E2E match_let_tuple_fusion"
