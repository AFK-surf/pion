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
#   5. wlib <- wplain (no handles) <- wmix (handles): one generic's instances for
#      the same types, emitted as weak symbols by both, keep wmix's release points,
#      and so does a generic of wlib that wplain calls without an instance.
set -eu
. "$(dirname -- "$0")/../lib.sh"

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
  [ "$GOT" = "441" ] || fail "aliased $FLAG printed '$GOT'"
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/aliased.wasm" "$P/aliased"
    GOT="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/aliased.wasm")"
    [ "$GOT" = "441" ] || fail "aliased wasm32 $FLAG printed '$GOT'"
  fi
done
echo "p_weak_ref import aliases ok"

# 2e. wlib's generics instantiated for the same types by wplain (no handles in its
#     graph) and by wmix (handles): their weak copies must not stand in for each
#     other, nor `Plain` and `Hidden` share one canonical instance in wmix.
for FLAG in "" --release; do
  PION_VERIFY_MONO_CANON=1 "$PIONC" build $FLAG -o "$TMP_DIR/wmix" "$P/wmix"
  "$TMP_DIR/wmix" > "$TMP_DIR/wmix.txt"
  cmp -s "$DIR/wmix/expected.txt" "$TMP_DIR/wmix.txt" || { diff -u "$DIR/wmix/expected.txt" "$TMP_DIR/wmix.txt" >&2 || :; fail "wmix $FLAG output mismatch"; }
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/wmix.wasm" "$P/wmix"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/wmix.wasm" > "$TMP_DIR/wmix_wasm.txt"
    cmp -s "$DIR/wmix/expected.txt" "$TMP_DIR/wmix_wasm.txt" || fail "wmix wasm32 $FLAG output mismatch"
  fi
done
echo "p_weak_ref weak instances across packages ok"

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

# 2c. One package, two files: only factory.pion uses the handles, and only inside a
#     body. Rebuilding main.pion alone must keep main's release points.
mkdir -p "$P/two/src"
printf '[package]\nname = "two"\nversion = "0.1.0"\n' > "$P/two/pion.toml"
cat > "$P/two/src/factory.pion" <<'PION'
///|
fn make() -> (() -> Int, () -> Bool) {
  let s = Strong::new(7)
  let w = s.downgrade()
  (fn() -> Int { s.get() }, fn() -> Bool { w.is_alive() })
}
PION
two_main() {
  cat > "$P/two/src/main.pion" <<PION
///|
pub fn main(world : World) -> Int {
  let alive = {
    let (read, probe) = make()
    ignore(read())
    probe
  }
  io_println(world, "$1 " + (if alive() { "alive" } else { "released" }))
  0
}
PION
}
for FLAG in "" --release; do
  two_main one
  "$PIONC" build $FLAG -o "$TMP_DIR/two" "$P/two"
  [ "$("$TMP_DIR/two")" = "one released" ] || fail "two files cold $FLAG"
  two_main two
  "$PIONC" build $FLAG -o "$TMP_DIR/two" "$P/two"
  [ "$("$TMP_DIR/two")" = "two released" ] || fail "two files incremental $FLAG"
  PION_CACHE_DIR="$TMP_DIR/cas_cold$FLAG" "$PIONC" build $FLAG -o "$TMP_DIR/two_cold" "$P/two"
  [ "$("$TMP_DIR/two_cold")" = "two released" ] || fail "two files fresh cache $FLAG"
done
# A file that starts using the handles changes how the unchanged ones compile.
sed -e 's|let s = Strong::new(7)|let s = 7|' -e 's|let w = s.downgrade()||' -e 's|s.get()|s|' -e 's|w.is_alive()|s < 0|' "$P/two/src/factory.pion" > "$P/two/src/plain"
cp "$P/two/src/factory.pion" "$TMP_DIR/factory.pion"
mv "$P/two/src/plain" "$P/two/src/factory.pion"
two_main three
"$PIONC" build -o "$TMP_DIR/two" "$P/two"
cp "$TMP_DIR/factory.pion" "$P/two/src/factory.pion"
"$PIONC" build -o "$TMP_DIR/two" "$P/two"
[ "$("$TMP_DIR/two")" = "three released" ] || fail "two files after factory.pion started using handles"
echo "p_weak_ref two-file incremental ok"

# 2d. The record of handle use in stubs takes no user name, and private declarations
#     of a dependency are seen through them.
mkdir -p "$P/owner/src" "$P/client/src"
printf '[package]\nname = "owner"\nversion = "0.1.0"\n' > "$P/owner/pion.toml"
printf '[package]\nname = "client"\nversion = "0.1.0"\n\n[dependencies]\nowner = { path = "../owner" }\n' > "$P/client/pion.toml"
cat > "$P/owner/src/lib.pion" <<'PION'
///|
pub struct __pion_uses_handles {
  pub value : Int
}

///|
struct Secret {
  w : Weak[Int]
}

///|
pub struct Outer {
  inner : Secret
}

///|
pub fn outer() -> Outer {
  Outer::{ inner: Secret::{ w: Strong::new(1).downgrade() } }
}

///|
pub fn alive(o : Outer) -> Bool {
  o.inner.w.is_alive()
}
PION
client() {
  printf 'import "owner"\n\n%s\n\n///|\npub fn main(world : World) -> Int {\n  %s\n  io_println(world, owner::__pion_uses_handles::{ value: 5 }.value.to_string())\n  0\n}\n' "$1" "$2" > "$P/client/src/main.pion"
}
for STEP in 1 2; do
  client "" "ignore((owner::alive(owner::outer()), $STEP))"
  for STRICT in 0 1; do
    PION_STRICT_STUB=$STRICT "$PIONC" build -o "$TMP_DIR/client" "$P/client"
    [ "$("$TMP_DIR/client")" = "5" ] || fail "client step $STEP strict $STRICT"
  done
done
cross() {
  client "$2" "$3"
  for STRICT in 0 1; do
    OUT="$(PION_STRICT_STUB=$STRICT "$PIONC" check --json "$P/client" || :)"
    printf '%s' "$OUT" | grep -q '"code":"E_NOT_SEND"' || fail "private field $1 strict $STRICT: $OUT"
  done
}
cross let 'let O : Option[owner::Outer] = None' 'ignore(0)'
cross channel '' 'let ch : Channel[owner::Outer] = Channel::new(1); ignore(ch)'
cross mutex '' 'let m = Mutex::new(owner::outer()); ignore(m)'
cross spawn '' 'let o = owner::outer(); scope(world, fn(s : Scope) -> Unit { spawn(s, fn() -> Unit { let p = move o; ignore(owner::alive(p)) }) })'
echo "p_weak_ref stubs ok"

# 4. Tooling.
FMT="$("$PIONC" fmt --check --json "$DIR/wcore" "$DIR/wfacade" "$DIR/app" "$DIR/handlers" "$DIR/aliased" "$DIR/wlib" "$DIR/wplain" "$DIR/wmix" || :)"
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
  NEG_BODY=$(strip_json_files "$TMP_DIR" < "$TMP_DIR/neg.log")
  if printf '%s\n' "$NEG_BODY" | grep -q 'ICE'; then fail "neg $1 reached the backend: $(cat "$TMP_DIR/neg.log")"; fi
}
neg closure_var E_NOT_SEND 'let f = fn() -> Unit { ignore(w.is_alive()) }; scope(world, fn(c : Scope) -> Unit { spawn(c, f) })'
neg closure_move E_NOT_SEND 'let f = fn() -> Unit { ignore(w.is_alive()) }; let ch : Channel[() -> Unit] = Channel::new(1); ignore(ch.send(move f))'
neg mutex_push E_MISSING_TYPE 'let m = Mutex::new([]); m.lock().push(w); scope(world, fn(c : Scope) -> Unit { spawn(c, fn() -> Unit { ignore(m.lock().length()) }) })'
neg mutex_set E_MISSING_TYPE 'let m = Mutex::new(None); m.set(Some(w)); scope(world, fn(c : Scope) -> Unit { spawn(c, fn() -> Unit { ignore(m.lock()) }) })'
neg late_fill_spawn E_NOT_SEND 'let xs = []; let f = fn() -> Unit { ignore(xs.length()) }; xs.push(w); scope(world, fn(c : Scope) -> Unit { spawn(c, move f) })'
neg late_fill_send E_NOT_SEND 'let m = Map([]); let f = fn() -> Unit { ignore(m.length()) }; m.set("k", w); let ch : Channel[() -> Unit] = Channel::new(1); ignore(ch.send(move f))'
neg channel_type E_NOT_SEND 'let ch : Channel[Weak[Int]] = Channel::new(1); ignore(ch.send(move w))'
echo "p_weak_ref: all ok"
