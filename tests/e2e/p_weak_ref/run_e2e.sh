#!/bin/sh
# `Strong[T]` / `Weak[T]` (SPEC.md §3.3, §4.1.2) across three packages:
#   wcore (declares structs, generics and functions over them) <- wfacade
#   (`pub use`) <- app (every `T` representation, release points, re-entrant
#   drops, cycles through callbacks, erased generics).
# Verifies:
#   1. app prints expected.txt (all `ok`) under Native dev / `--release` and
#      Wasm32 dev / `--release`: release points do not depend on the optimizer.
#   2. Cold vs hot CAS, `PION_STRICT_STUB=1`, and rebuilds after editing a body
#      and a struct layout in wcore.
#   3. Native ASan + LSan, dev and `--release`: no use-after-free, no double
#      free, no leak (the cycles in app are really broken).
#   4. `fmt --check`, `lint`, `query`, and `E_NOT_SEND` from the CLI.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p_weak_ref"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
cp -R "$DIR" "$TMP_DIR/pkgs"
P="$TMP_DIR/pkgs"
WANT="$DIR/expected.txt"
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

fail() {
  echo "FAIL: p_weak_ref $*" >&2
  exit 1
}
check_out() {
  if ! cmp -s "$WANT" "$2"; then
    diff -u "$WANT" "$2" >&2 || :
    fail "$1 output mismatch"
  fi
  echo "p_weak_ref $1 ok"
}
if grep -v ' ok$' "$WANT" >&2; then fail "expected.txt holds a failing line"; fi

# 1 + 2. Backends, cold / hot / strict stubs.
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = dev ] || FLAG="--release"
  "$PIONC" build $FLAG -o "$TMP_DIR/app_$MODE" "$P/app"
  "$TMP_DIR/app_$MODE" > "$TMP_DIR/native_$MODE.txt"
  check_out "native $MODE" "$TMP_DIR/native_$MODE.txt"
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/app_$MODE.wasm" "$P/app"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app_$MODE.wasm" > "$TMP_DIR/wasm_$MODE.txt"
    check_out "wasm32 $MODE" "$TMP_DIR/wasm_$MODE.txt"
  fi
done
"$PIONC" build -o "$TMP_DIR/app_hot" "$P/app"
"$TMP_DIR/app_hot" > "$TMP_DIR/hot.txt"
check_out "hot CAS" "$TMP_DIR/hot.txt"
PION_STRICT_STUB=1 "$PIONC" build -o "$TMP_DIR/app_stub" "$P/app"
"$TMP_DIR/app_stub" > "$TMP_DIR/stub.txt"
check_out "strict stubs" "$TMP_DIR/stub.txt"
grep -q 'Weak\[Tree\]' "$PION_CACHE_DIR"/sig/*.pionsig || fail ".pionsig lacks Weak[Tree]"

# 2a. Import aliases named `Strong` / `Weak` win over the built-ins.
for FLAG in "" --release; do
  "$PIONC" build $FLAG -o "$TMP_DIR/aliased" "$P/aliased"
  GOT="$("$TMP_DIR/aliased")"
  [ "$GOT" = "176" ] || fail "aliased $FLAG printed '$GOT'"
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/aliased.wasm" "$P/aliased"
    GOT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/aliased.wasm")"
    [ "$GOT" = "176" ] || fail "aliased wasm32 $FLAG printed '$GOT'"
  fi
done
echo "p_weak_ref import aliases ok"

# 3. ASan + LSan.
CC_BIN="${CC:-cc}"
ASAN_LIB="${PION_ASAN_RT_LIB:-}"
if [ -z "$ASAN_LIB" ] || [ ! -f "$ASAN_LIB" ]; then
  ASAN_LIB="$TMP_DIR/libpionrt_asan.a"
  CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$ASAN_LIB" || ASAN_LIB=""
fi
if [ -n "$ASAN_LIB" ]; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = dev ] || FLAG="--release"
    A="$TMP_DIR/libapp_$MODE.a"
    "$PIONC" build $FLAG --emit-staticlib "$A" "$P/app"
    "$CC_BIN" -fsanitize=address -Wl,--whole-archive "$A" -Wl,--no-whole-archive "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/asan_$MODE" 2>/dev/null \
      || "$CC_BIN" -fsanitize=address -Wl,-force_load,"$A" "$ASAN_LIB" -lm -lpthread -o "$TMP_DIR/asan_$MODE"
    "$TMP_DIR/asan_$MODE" > "$TMP_DIR/asan_$MODE.txt" || fail "ASan/LSan $MODE reported an error"
    check_out "ASan/LSan $MODE" "$TMP_DIR/asan_$MODE.txt"
  done
else
  echo "NOTE: cc -fsanitize=address unavailable; skipping p_weak_ref ASan check"
fi

# 2b. Incremental rebuilds: a body edit, then a new field before the weak link.
sed 's|"dead"$|"gone"|' "$DIR/wcore/src/lib.pion" > "$P/wcore/src/lib.pion"
cmp -s "$DIR/wcore/src/lib.pion" "$P/wcore/src/lib.pion" && fail "body edit did not apply"
"$PIONC" build -o "$TMP_DIR/app_body" "$P/app"
"$TMP_DIR/app_body" > "$TMP_DIR/body.txt" || :
[ "$(grep -v ' ok$' "$TMP_DIR/body.txt")" = "xpkg parent freed FAIL" ] || fail "rebuild after a wcore body edit: $(grep -v ' ok$' "$TMP_DIR/body.txt")"
sed -e 's|^  pub mut parent : Weak\[Tree\]|  pub tag : Strong[Int]\n&|' -e 's|parent: Weak::empty()|tag: Strong::new(1), &|' \
  "$DIR/wcore/src/lib.pion" > "$P/wcore/src/lib.pion.new"
mv "$P/wcore/src/lib.pion.new" "$P/wcore/src/lib.pion"
grep -q 'pub tag' "$P/wcore/src/lib.pion" || fail "layout edit did not apply"
"$PIONC" build -o "$TMP_DIR/app_layout" "$P/app"
"$TMP_DIR/app_layout" > "$TMP_DIR/layout.txt"
check_out "rebuild after a wcore layout edit" "$TMP_DIR/layout.txt"

# 4. Tooling.
FMT="$("$PIONC" fmt --check --json "$DIR/wcore" "$DIR/wfacade" "$DIR/app" "$DIR/handlers" "$DIR/aliased" || :)"
printf '%s' "$FMT" | grep -q '"ok":true' || fail "fmt --check: $FMT"
for K in wcore wfacade app; do
  LINT="$("$PIONC" lint --json "$DIR/$K" || :)"
  printf '%s' "$LINT" | grep -q '"ok":true' || fail "lint $K: $LINT"
done
SIGQ="$("$PIONC" query sig --json "$DIR/wcore")"
printf '%s' "$SIGQ" | grep -q 'Weak\[Tree\]' || fail "query sig: $SIGQ"
AN="$("$PIONC" query analyze --json "$DIR/wcore")"
printf '%s' "$AN" | grep -q 'builtin::Weak::upgrade' || fail "query analyze: $AN"
"$PIONC" query types --json "$DIR/wcore" | grep -q 'builtin::Strong::new' || fail "query types lacks builtin::Strong::new"
"$PIONC" query defs --json "$DIR/wcore" | grep -q '"name":"Tree"' || fail "query defs"
cat > "$TMP_DIR/neg.pion" <<'PION'
pub fn main(world : World) -> Int {
  let s = Strong::new(1)
  let w = s.downgrade()
  scope(world, fn(sc : Scope) -> Unit {
    spawn(sc, fn() -> Unit {
      let _ = (move w).is_alive()
    })
  })
  0
}
PION
NEG="$("$PIONC" check --json "$TMP_DIR/neg.pion" || :)"
printf '%s' "$NEG" | grep -q '"code":"E_NOT_SEND"' || fail "spawn with move: $NEG"
# `neg <label> <code> <statements>`: rejected by `check`, with `w : Weak[Int]` in scope.
neg() {
  printf 'pub fn main(world : World) -> Int {\n  let s = Strong::new(1)\n  let w = s.downgrade()\n  %s\n  0\n}\n' "$3" > "$TMP_DIR/neg.pion"
  NEG="$("$PIONC" check --json "$TMP_DIR/neg.pion" || :)"
  printf '%s' "$NEG" | grep -q "\"code\":\"$2\"" || fail "neg $1 expected $2: $NEG"
  if "$PIONC" build -o "$TMP_DIR/neg" "$TMP_DIR/neg.pion" > "$TMP_DIR/neg.log" 2>&1; then fail "neg $1 built"; fi
  if grep -q 'ICE' "$TMP_DIR/neg.log"; then fail "neg $1 reached the backend: $(cat "$TMP_DIR/neg.log")"; fi
}
neg closure_var E_NOT_SEND 'let f = fn() -> Unit { ignore(w.is_alive()) }; scope(world, fn(c : Scope) -> Unit { spawn(c, f) })'
neg closure_move E_NOT_SEND 'let f = fn() -> Unit { ignore(w.is_alive()) }; let ch : Channel[() -> Unit] = Channel::new(1); ignore(ch.send(move f))'
neg mutex_push E_MISSING_TYPE 'let m = Mutex::new([]); m.lock().push(w); scope(world, fn(c : Scope) -> Unit { spawn(c, fn() -> Unit { ignore(m.lock().length()) }) })'
neg mutex_set E_MISSING_TYPE 'let m = Mutex::new(None); m.set(Some(w)); scope(world, fn(c : Scope) -> Unit { spawn(c, fn() -> Unit { ignore(m.lock()) }) })'
neg channel_type E_NOT_SEND 'let ch : Channel[Weak[Int]] = Channel::new(1); ignore(ch.send(move w))'
echo "p_weak_ref: all ok"
