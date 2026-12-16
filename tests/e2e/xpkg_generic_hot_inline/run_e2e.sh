#!/bin/sh
# Cross-package generic hot-loop inlining (Native --release only):
# 1. `dep::Q::push[Int]` (a cold literal `panic` guard plus a cold `return self.grow(x)` to a
#    private generic method) is inlined into the app's hot loop; `grow` stays a call to the
#    weak mono emitted in the app's unit, and links. The grow path runs (1,000 pushes from
#    capacity 2) and the panic path aborts with its message.
# 2. Negative: `push_bump` (calls a private non-generic helper) stays a call.
# 3. dev, --release and Wasm32 dev / --release print the same output; Wasm32 --release
#    still calls `push` (the rule is Native-only).
set -eu
. "$(dirname -- "$0")/../lib.sh"
unset PION_TARGET || true

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
APP="$ROOT_DIR/tests/e2e/xpkg_generic_hot_inline/ws/app"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
EXPECT="xghi hot=1001498500 neg=4950"

check() {
  if [ "$2" != "$EXPECT" ]; then
    echo "FAIL: xpkg_generic_hot_inline $1: got '$2', expected '$EXPECT'" >&2
    exit 1
  fi
  echo "xpkg_generic_hot_inline $1 ok"
}

PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" build --release --emit-ssa "$TMP_DIR/rel.ssa" -o "$TMP_DIR/rel" "$APP"
check "native release" "$("$TMP_DIR/rel")"
python3 - "$TMP_DIR/rel.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
def body(name):
    m = re.search(r"function [^\n]*_fn_%s\([^\n]*\)\s*\{(.*?)\n\}" % name, ssa, re.S)
    assert m, name + " not found"
    return m.group(1)
hot, neg = body("hot"), body("hot_neg")
assert not re.search(r"call \$\S*Q__push__mono", hot), "push not inlined into hot:\n" + hot
assert re.search(r"call \$\S*Q__grow__mono", hot), "cold grow call missing from hot:\n" + hot
assert re.search(r"call \$\S*Q__push_ubump__mono|call \$\S*Q__push_bump__mono", neg), "push_bump must stay a call:\n" + neg
print("xpkg_generic_hot_inline SSA: push inlined, grow called, push_bump not inlined")
PY

set +e
"$TMP_DIR/rel" panic > "$TMP_DIR/panic.out" 2> "$TMP_DIR/panic.err"
RC=$?
set -e
if [ "$RC" -eq 0 ] || ! grep -q 'dep::Q: push while busy' "$TMP_DIR/panic.err"; then
  echo "FAIL: xpkg_generic_hot_inline panic path: rc=$RC stderr:" >&2
  cat "$TMP_DIR/panic.err" >&2
  exit 1
fi
echo "xpkg_generic_hot_inline native release panic path ok (rc=$RC)"

PION_CACHE_DIR="$CAS_DIR/dev" "$PIONC" build -o "$TMP_DIR/dev" "$APP"
check "native dev" "$("$TMP_DIR/dev")"

if command -v node >/dev/null 2>&1; then
  for MODE in "" --release; do
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build $MODE --target wasm32 --emit-ssa "$TMP_DIR/w.ssa" -o "$TMP_DIR/app.wasm" "$APP"
    check "wasm32 ${MODE:-dev}" "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app.wasm")"
  done
  python3 - "$TMP_DIR/w.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
m = re.search(r"function [^\n]*_fn_hot\([^\n]*\)\s*\{(.*?)\n\}", ssa, re.S)
assert m and re.search(r"call \$\S*Q__push__mono", m.group(1)), "Wasm32 --release must keep the push call"
print("xpkg_generic_hot_inline Wasm32 --release keeps push a call")
PY
else
  echo "NOTE: node unavailable; skipping xpkg_generic_hot_inline Wasm32"
fi

echo "PASS: xpkg_generic_hot_inline (SSA + native dev/release + panic path + Wasm32 dev/release)"
