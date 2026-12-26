#!/bin/sh
# Inline `val struct` enum payloads (`qbe_enum_field_inline_words`):
# 1. `hot.pion`: the 32 B key of `Act::Send` / `Act::Deliver` lives in the enum
#    payload (48 B / 80 B enum objects), `Router::send` neither retains nor boxes its
#    key, and `self.path[i]` / `[self.me, target]` feeding them never box a key.
# 2. `--profile=alloc,rc`: 0 `alloc:flat_unbox`, no per-round `alloc:val_struct`,
#    nothing leaked.
# 3. `xpkg/`: an enum of one package holding another package's key inline, built
#    and matched in a third package (dev, --release, Wasm32).
# 4. `adversarial.pion`: same output in dev, --release, ASan+LSan and Wasm32.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/inline_pod_enum_payload"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
export PION_CACHE_DIR="$CAS_DIR/dev"
EXPECT_HOT="hot 2371426867632290681"
EXPECT_XPKG="xpkg 33 56948 2707"

check() {
  if ! diff -u "$DIR/expected.txt" "$2"; then
    echo "FAIL: inline_pod_enum_payload adversarial $1" >&2
    exit 1
  fi
  echo "inline_pod_enum_payload adversarial $1 ok"
}
check_hot() {
  if [ "$2" != "$EXPECT_HOT" ]; then
    echo "FAIL: inline_pod_enum_payload hot $1: got '$2', expected '$EXPECT_HOT'" >&2
    exit 1
  fi
  echo "inline_pod_enum_payload hot $1 ok"
}

# 1. Layout and key boxes in the SSA.
for MODE in "" --release; do
  "$PIONC" build $MODE --emit-ssa "$TMP_DIR/hot.ssa" -o "$TMP_DIR/hot_bin" "$DIR/hot.pion"
  python3 -S - "$TMP_DIR/hot.ssa" "${MODE:-dev}" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
def body(name):
    m = re.search(r"function [^\n]*\$[^\s(]*%s\([^\n]*\)\s*\{(.*?)\n\}" % re.escape(name), ssa, re.S)
    return m.group(1) if m else None
key_box = re.compile(r"\$pion_alloc_uninit\(w 32, w 4\b")
for fn in ("on_probe", "pair_sum", "deliver", "send"):
    b = body(fn)
    if b is not None:
        assert not key_box.search(b), "%s (%s) still boxes a Key:\n%s" % (fn, sys.argv[2], b)
        # `$pion_box4(w <meta>, ...)`, its constant-meta entry `$pion_box4_m<hex>(...)`
        # or its meta-last entry `$pion_box4_r(..., w <meta>)`.
        metas = [int(d or r) if (d or r) else int(h, 16) for d, h, r in re.findall(r"\$pion_box4(?:\(w (\d+)|_m([0-9a-f]{4})\(|_r\([^)\n]*, w (\d+)\))", b)]
        assert not any(m % 512 == 4 for m in metas), "%s (%s) still boxes a Key:\n%s" % (fn, sys.argv[2], b)
s = body("send")
if s is not None:
    assert "$pion_rc_inc" not in s, "send (%s) retains its key:\n%s" % (sys.argv[2], s)
allocs = re.findall(r"\$pion_alloc_uninit\(w (\d+), w (\d+), l (\w+)", ssa)
assert ("48", "5", "0") in allocs, "no 48 B inline Act::Send (%s): %s" % (sys.argv[2], allocs)
assert ("80", "4101", "32") in allocs, "no 80 B inline Act::Deliver with its Bytes at slot 5 (%s): %s" % (sys.argv[2], allocs)
print("inline_pod_enum_payload SSA %s: inline payloads, 0 key boxes ok" % sys.argv[2])
PY
  check_hot "native ${MODE:-dev}" "$("$TMP_DIR/hot_bin")"
done

PROF_LIB="${PION_RT_PROF_LIB:-$ROOT_DIR/out/libpionrt_prof.a}"
if [ -s "$PROF_LIB" ]; then
  for P in hot adversarial; do
    env -u PION_RT_LIB PION_RT_PROF_LIB="$PROF_LIB" PION_CACHE_DIR="$CAS_DIR/prof" \
      "$PIONC" run --profile=alloc,rc --profile-out "$TMP_DIR/$P.prof.json" "$DIR/$P.pion" > "$TMP_DIR/$P.prof.out"
  done
  # (the profile report follows the program's own output)
  [ "$(head -n 1 "$TMP_DIR/hot.prof.out")" = "$EXPECT_HOT" ] || { echo "FAIL: hot under --profile" >&2; exit 1; }
  head -n "$(wc -l < "$DIR/expected.txt")" "$TMP_DIR/adversarial.prof.out" | diff -u "$DIR/expected.txt" -
  python3 -S - "$TMP_DIR/hot.prof.json" "$TMP_DIR/adversarial.prof.json" <<'PY'
import json, sys
for i, p in enumerate(sys.argv[1:]):
    d = json.load(open(p))
    m = d["managed"]
    reasons = {r["reason"]: r["count"] for r in d.get("alloc_reasons", [])}
    if i == 0:
        assert (m["inuse_count"], m["inuse_bytes"]) == (0, 0) and m["alloc_count"] == m["free_count"], "%s leaks: %s" % (p, m)
    else:
        # adversarial.pion keeps only its 5 globals alive: the constant `CK` (one 48 B
        # enum, key inline), `EQ_CALLS`, and the `SAVED` mutex with the `Box1` and the
        # key box its `impl Eq` stored. Only the count is exact: the mutex's bytes follow
        # the platform's lock (`pthread_mutex_t` / `SRWLOCK`).
        assert m["inuse_count"] == 5 and m["alloc_count"] == m["free_count"] + 5 and m["inuse_bytes"] > 0, "%s leaks: %s" % (p, m)
    if i == 0:
        # Only the setup boxes keys (`Router.me`, `key()` results stored in fields):
        # nothing per round of the 2000-round loop.
        assert reasons.get("alloc:flat_unbox", 0) == 0, "hot.pion unboxes keys: %s" % reasons
        assert reasons.get("alloc:val_struct", 0) < 20, "hot.pion boxes keys per round: %s" % reasons
        print("inline_pod_enum_payload profile: %d allocs, 0 flat_unbox, %d val_struct, inuse=0 ok" % (m["alloc_count"], reasons.get("alloc:val_struct", 0)))
PY
else
  echo "NOTE: no libpionrt_prof.a; skipping --profile=alloc,rc"
fi

# 3. Cross-package: `route::Msg` holds `keys::Key` inline; `app` builds and matches it too.
cp -R "$DIR/xpkg" "$TMP_DIR/xpkg"
check_xpkg() {
  if [ "$2" != "$EXPECT_XPKG" ]; then
    echo "FAIL: inline_pod_enum_payload xpkg $1: got '$2', expected '$EXPECT_XPKG'" >&2
    exit 1
  fi
  echo "inline_pod_enum_payload xpkg $1 ok"
}
check_xpkg "native dev" "$("$PIONC" run "$TMP_DIR/xpkg/app")"
check_xpkg "native release" "$(PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" run --release "$TMP_DIR/xpkg/app")"

# 4. Adversarial matrix.
SRC="$DIR/adversarial.pion"
"$PIONC" run "$SRC" > "$TMP_DIR/dev.out"
check "native dev" "$TMP_DIR/dev.out"
PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" run --release "$SRC" > "$TMP_DIR/rel.out"
check "native release" "$TMP_DIR/rel.out"

if command -v node >/dev/null 2>&1; then
  for MODE in "" --release; do
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/adv.wasm" "$SRC"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/adv.wasm" > "$TMP_DIR/wasm.out"
    check "wasm32 ${MODE:-dev}" "$TMP_DIR/wasm.out"
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/hot.wasm" "$DIR/hot.pion"
    check_hot "wasm32 ${MODE:-dev}" "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/hot.wasm")"
    PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" build $MODE --target wasm32 -o "$TMP_DIR/xpkg.wasm" "$TMP_DIR/xpkg/app"
    check_xpkg "wasm32 ${MODE:-dev}" "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/xpkg.wasm")"
  done
else
  echo "NOTE: node unavailable; skipping inline_pod_enum_payload Wasm32"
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
    for P in adversarial hot; do
      PION_CACHE_DIR="$CAS_DIR/asan" "$PIONC" build $MODE --emit-obj "$TMP_DIR/$P.o" "$DIR/$P.pion"
      "$CC_BIN" -fsanitize=address "$TMP_DIR/$P.o" "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/${P}_asan"
    done
    ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/adversarial_asan" > "$TMP_DIR/asan.out"
    check "ASan/LSan ${MODE:-dev}" "$TMP_DIR/asan.out"
    check_hot "ASan/LSan ${MODE:-dev}" "$(ASAN_OPTIONS="$ASAN_OPTS" "$TMP_DIR/hot_asan")"
  done
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = 1 ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but cc -fsanitize=address is unavailable" >&2
  exit 1
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping inline_pod_enum_payload ASan"
fi

echo "[PASS] inline_pod_enum_payload"
