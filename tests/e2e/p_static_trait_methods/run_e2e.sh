#!/bin/sh
# Static (no `self`) trait methods: `T::m(...)` through a trait bound and
# `Type::m(...)` on an `impl Trait for Type` target.
#   1. single package (generic propagation, multiple bounds, RC payloads,
#      closures, builtin / struct / enum targets, inference from the expected
#      return type): native dev == release == Wasm32 dev == Wasm32 release ==
#      ASan/LSan dev/release (0 leaks);
#   2. 3-package workspace (cross-package traits and impls, `pub use`
#      re-exported trait and type, imported generic monomorphized with a local
#      impl, `.pionstub` under PION_STRICT_STUB=1): same 6-way parity;
#      Static impl methods returning `Result[Self, E]`, a boxed `Option`, a
#      tuple, a wide `Result` or a `val struct` take `%__sret` (`pionc-v0.45`),
#      receiver methods do not;
#   3. `mut_global`: a mutable global reached through `T::m` / `Type::m` (and a
#      method of an imported impl on a built-in type) is E_NOT_SEND in `spawn`,
#      also when the `spawn` is inside the generic fn (checked per instantiation).
#   4. `check --fix` leaves a static method called on a value (path-call
#      fix-it, no edit) and an impl first parameter named against the trait
#      (no edit) unchanged.
#   5. which trait `x.m(...)` / `Type::m(...)` means when several give the type
#      an `m`: the traits a file can name first, file by file (from sources and
#      from the `.pionstub`); `Trait::m(x, ...)`, also past an own or built-in
#      `m`; the order in which top-level `let`s that run such methods start.
#      `check --fix` turns an ambiguous call into the one it has been.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
HERE="$ROOT_DIR/tests/e2e/p_static_trait_methods"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

HAVE_ASAN=0
CC_BIN="${CC:-cc}"
# Reuse the gate's shared ASan runtime; build one only when run on its own.
ASAN_RT="${PION_RT_ASAN_LIB:-${PION_ASAN_RT_LIB:-}}"
printf 'int main(void){return 0;}\n' > "$TMP_DIR/asan_probe.c"
if "$CC_BIN" -fsanitize=address "$TMP_DIR/asan_probe.c" -o "$TMP_DIR/asan_probe" >/dev/null 2>&1 &&
  "$TMP_DIR/asan_probe" >/dev/null 2>&1 &&
  if [ -n "$ASAN_RT" ] && [ -s "$ASAN_RT" ]; then
    cp "$ASAN_RT" "$TMP_DIR/libpionrt_asan.a"
  else
    CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" address "$TMP_DIR/libpionrt_asan.a" >/dev/null 2>&1
  fi; then
  HAVE_ASAN=1
  printf '#!/bin/sh\nexec "%s" -fsanitize=address "$@"\n' "$CC_BIN" > "$TMP_DIR/cc_asan.sh"
  chmod +x "$TMP_DIR/cc_asan.sh"
elif [ "${PION_REQUIRE_SANITIZERS:-0}" = "1" ]; then
  echo "FAIL: PION_REQUIRE_SANITIZERS=1 but ASan is unavailable" >&2
  exit 1
fi

# parity <name> <input> <expected.txt>
parity() {
  name="$1"
  input="$2"
  expected="$3"
  PION_STRICT_STUB=1 "$PIONC" build -o "$TMP_DIR/$name.dev" "$input"
  "$TMP_DIR/$name.dev" > "$TMP_DIR/$name.dev.out"
  diff -u "$expected" "$TMP_DIR/$name.dev.out"
  "$PIONC" build --release -o "$TMP_DIR/$name.rel" "$input"
  "$TMP_DIR/$name.rel" > "$TMP_DIR/$name.rel.out"
  diff -u "$expected" "$TMP_DIR/$name.rel.out"
  if command -v node >/dev/null 2>&1; then
    for mode in "" --release; do
      "$PIONC" build $mode --target wasm32 -o "$TMP_DIR/$name.wasm" "$input"
      node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/$name.wasm" > "$TMP_DIR/$name.wasm.out"
      diff -u "$expected" "$TMP_DIR/$name.wasm.out"
    done
  fi
  if [ "$HAVE_ASAN" = "1" ]; then
    for mode in "" --release; do
      CC="$TMP_DIR/cc_asan.sh" PION_RT_LIB="$TMP_DIR/libpionrt_asan.a" PION_CACHE_DIR="$TMP_DIR/cas_asan" \
        "$PIONC" build $mode -o "$TMP_DIR/$name.asan" "$input"
      "$TMP_DIR/$name.asan" > "$TMP_DIR/$name.asan.out"
      diff -u "$expected" "$TMP_DIR/$name.asan.out"
    done
  fi
}

# 1 + 2: single package and cross-package workspace.
cp -R "$HERE/single" "$HERE/ws" "$HERE/mgws" "$HERE/spws" "$HERE/pick" "$TMP_DIR/"
parity single "$TMP_DIR/single/main.pion" "$HERE/single/expected.txt"
parity ws "$TMP_DIR/ws/app" "$HERE/ws/expected.txt"
# `pionc-v0.45`: a static impl method returns through `%__sret`; a receiver
# method keeps the boxed return its `dyn` vtable wrapper calls.
"$PIONC" build --emit-ssa "$TMP_DIR/single.ssa" -o "$TMP_DIR/single.sret" "$TMP_DIR/single/main.pion"
impl_hdr() {
  grep "function .*\$pion_impl_Dec_$1(" "$TMP_DIR/single.ssa" | head -1
}
for m in Int_dec Int_pair Int_wide Int_big Int_mkv V3_dec V3_pair V3_wide V3_big V3_mkv; do
  impl_hdr "$m" | grep -q '(l %__sret' || { echo "FAIL: impl Dec $m must return through %__sret" >&2; exit 1; }
done
for m in Int_shape V3_shape; do
  h=$(impl_hdr "$m")
  [ -n "$h" ] && ! printf '%s\n' "$h" | grep -q '%__sret' || { echo "FAIL: receiver method $m must keep its boxed return: $h" >&2; exit 1; }
done

# 3: mutable globals reached through static trait calls across `spawn`.
expect_not_send() {
  set +e
  out=$("$PIONC" check --json "$1")
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { echo "FAIL: $1 must not check: $out" >&2; exit 1; }
  n=$(printf '%s' "$out" | python3 -S -c 'import json, sys; print(sum(1 for d in json.load(sys.stdin)["diagnostics"] if d["code"] == "E_NOT_SEND"))')
  [ "$n" = "$2" ] || { echo "FAIL: $1: expected $2 E_NOT_SEND, got $n: $out" >&2; exit 1; }
}
expect_not_send "$TMP_DIR/mgws/app" 1
expect_not_send "$TMP_DIR/mgws/app2" 1
expect_not_send "$TMP_DIR/mgws/app3" 2
# A generic fn's own `spawn` reaching `T::mk` (directly, through a generic
# helper, through generic forwarding, across packages and the `.pionstub`
# `sp_dep:` marks) is checked at each concrete instantiation; clean impls pass.
PION_STRICT_STUB=1 "$PIONC" build -o "$TMP_DIR/spws_ok" "$TMP_DIR/spws/ok"
[ "$("$TMP_DIR/spws_ok")" = "SPWS_OK" ] || { echo "FAIL: spws/ok output" >&2; exit 1; }
find "$PION_CACHE_DIR" -name '*.pionstub' -exec cat {} + | grep -q 'sp_dep:f:fwd#0->Mk::mk' ||
  { echo "FAIL: lib .pionstub lacks sp_dep:f:fwd#0->Mk::mk" >&2; exit 1; }
expect_not_send "$TMP_DIR/spws/app" 4

# 4: `check --fix` leaves alone what it cannot rewrite exactly: static trait
# methods called on a value (a fix-it naming the path call, no edit) and a
# first parameter named against the trait (a rename alone could rebind the
# body's uses of the old name).
cp -R "$HERE/fix" "$TMP_DIR/"
for f in dot rename; do
  set +e
  out=$("$PIONC" check --fix --json "$TMP_DIR/fix/$f.pion")
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { echo "FAIL: fix/$f.pion must not check: $out" >&2; exit 1; }
  cmp -s "$HERE/fix/$f.pion" "$TMP_DIR/fix/$f.pion" || { echo "FAIL: check --fix changed fix/$f.pion" >&2; exit 1; }
done
n=$("$PIONC" check --json "$TMP_DIR/fix/dot.pion" | python3 -S -c 'import json, sys
ds = json.load(sys.stdin)["diagnostics"]
print(sum(1 for d in ds if "call it by path" in d["fixit"] and "Int::mk(" in d["fixit"] and not d.get("edits")))')
[ "$n" = "3" ] || { echo "FAIL: fix/dot.pion: expected 3 path-call fix-its without edits, got $n" >&2; exit 1; }

# 5: methods of the same name from impls of several traits. `aaa` is a dependency
# that only `mid/src/b.pion` imports, and comes first in every order of packages.
parity pick "$TMP_DIR/pick/app" "$HERE/pick/expected.txt"
"$PIONC" check "$TMP_DIR/fix/two.pion" >/dev/null 2>&1 && { echo "FAIL: fix/two.pion must not check before --fix" >&2; exit 1; }
"$PIONC" check --fix "$TMP_DIR/fix/two.pion" >/dev/null
out=$("$PIONC" run "$TMP_DIR/fix/two.pion")
[ "$out" = "2 5" ] || { echo "FAIL: fix/two.pion after --fix: expected '2 5', got '$out'" >&2; exit 1; }

echo "[SUMMARY] p_static_trait_methods: single + 3-package workspace native/wasm32 dev+release (static impl methods through %__sret)$( [ "$HAVE_ASAN" = "1" ] && echo " + ASan/LSan") parity, mut_global E_NOT_SEND 8/8 (incl. spawn inside generic fns), check --fix leaves static dot-calls and receiver renames alone, same-named methods of several traits: 4-package workspace parity, check --fix keeps what the calls run"
echo "PASS: p_static_trait_methods"
