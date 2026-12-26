#!/bin/sh
# Trait method parameters: labels (`x~`) and optional (`x?`) parameters
# resolve against the trait's declaration on every call path (concrete
# receiver, built-in receiver, `T : Trait`, `dyn Trait`, static `T::m(...)`
# and `Type::m(...)`); an omitted `opt?` is `None` of its type, never a zero /
# empty value; and no trait method parameter takes a default.
#   1. single package (labels, named reordering, punning, `opt=` / `opt?=`,
#      `opt?` of scalars, `String`, `ImmBytes`, `Array`, a struct and `Self`,
#      a parameter named `None`, `mut` next to `opt?`, evaluation order), a
#      package constant named `None`, and a 3-package workspace (impls in
#      other packages, `.pionstub` under PION_STRICT_STUB=1): native dev ==
#      release == Wasm32 dev == Wasm32 release == ASan/LSan dev/release;
#   2. fail-closed declarations and calls: any trait method default, literal
#      or computed (with the reviewed reproducers of IO, `World`, callbacks,
#      undefined names, a negative `Int64`, `None`, `Double`, `ImmBytes`), is
#      rejected where it is declared and builds nothing; impl defaults /
#      labels that differ from the trait, renamed labeled / optional
#      parameters, a `self~` / `self?` receiver, a default on an impl method
#      the trait does not declare (also for an imported trait, strict stubs
#      off and on), `into`, arity, unknown and missing arguments on every call
#      path, closure parameters with labels / defaults; `query defs` shows
#      labels and `?`;
#   3. `pionc extract-lean` passes an omitted `opt?` as `Option.none`
#      through the dictionary and the impl call.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
HERE="$ROOT_DIR/tests/e2e/p_trait_method_defaults"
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

# parity <name> <input> <expected.txt> <native|wasm|asan>: dev and --release
# of one target agree with the expected output.
parity() {
  name="$1"
  input="$2"
  expected="$3"
  case "$4" in
    native)
      PION_STRICT_STUB=1 "$PIONC" build -o "$TMP_DIR/$name.dev" "$input"
      "$TMP_DIR/$name.dev" > "$TMP_DIR/$name.dev.out"
      diff -u "$expected" "$TMP_DIR/$name.dev.out"
      "$PIONC" build --release -o "$TMP_DIR/$name.rel" "$input"
      "$TMP_DIR/$name.rel" > "$TMP_DIR/$name.rel.out"
      diff -u "$expected" "$TMP_DIR/$name.rel.out"
      ;;
    wasm)
      for mode in dev rel; do
        flag=""
        [ "$mode" = rel ] && flag=--release
        "$PIONC" build $flag --target wasm32 -o "$TMP_DIR/$name.$mode.wasm" "$input"
        node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/$name.$mode.wasm" > "$TMP_DIR/$name.$mode.wasm.out"
        diff -u "$expected" "$TMP_DIR/$name.$mode.wasm.out"
      done
      ;;
    asan)
      for mode in dev rel; do
        flag=""
        [ "$mode" = rel ] && flag=--release
        CC="$TMP_DIR/cc_asan.sh" PION_RT_LIB="$TMP_DIR/libpionrt_asan.a" PION_CACHE_DIR="$TMP_DIR/cas_asan" \
          "$PIONC" build $flag -o "$TMP_DIR/$name.$mode.asan" "$input"
        "$TMP_DIR/$name.$mode.asan" > "$TMP_DIR/$name.$mode.asan.out"
        diff -u "$expected" "$TMP_DIR/$name.$mode.asan.out"
      done
      ;;
  esac
}

# 2. expect_codes <file> <code:count>...: exactly these diagnostics.
expect_codes() {
  f="$1"
  shift
  set +e
  out=$("$PIONC" check --json "$HERE/neg/$f")
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { echo "FAIL: neg/$f must not check: $out" >&2; exit 1; }
  got=$(printf '%s' "$out" | python3 -S -c '
import collections, json, sys
c = collections.Counter(d["code"] for d in json.load(sys.stdin)["diagnostics"])
print(" ".join("%s:%d" % kv for kv in sorted(c.items())))')
  [ "$got" = "$*" ] || { echo "FAIL: neg/$f: expected '$*', got '$got': $out" >&2; exit 1; }
}

# 2. fail-closed declarations and calls.
neg_checks() {
  expect_codes impl_default.pion E_TRAIT_METHOD_SIGNATURE:1
  expect_codes impl_label.pion E_TRAIT_METHOD_SIGNATURE:2
  expect_codes trait_into.pion E_TRAIT_METHOD_SIGNATURE:1
  expect_codes calls.pion E_ARITY_MISMATCH:3 E_TYPE_MISMATCH:11
  # Closure parameters take no labels, `?`, defaults or `into` (nested too).
  expect_codes closure_params.pion E_PARSE:5
  # Any trait method default, literal or computed: rejected at the declaration.
  expect_codes any_default.pion E_TRAIT_METHOD_SIGNATURE:20
  # `query defs` shows a trait method's labels and `?`.
  printf 'pub trait Fmt {\n  fn fmt(self : Self, w~ : Int, opt? : String, pad : Int) -> String\n}\n' > "$TMP_DIR/qdefs.pion"
  "$PIONC" query defs --json "$TMP_DIR/qdefs.pion" | grep -qF 'fmt(self: Self, w~: Int, opt?: String, pad: Int) -> String' ||
    { echo "FAIL: query defs lacks the trait method's labels / defaults" >&2; exit 1; }
}

# An imported trait's impl: an optional receiver (reported once), renamed labeled / optional
# parameters, an extra method with a default (source and strict stubs).
neg_workspace() {
  for st in 0 1; do
    set +e
    out=$(PION_STRICT_STUB=$st "$PIONC" check --json "$TMP_DIR/negws/app")
    set -e
    got=$(printf '%s' "$out" | python3 -S -c '
import collections, json, sys
c = collections.Counter(d["code"] for d in json.load(sys.stdin)["diagnostics"])
print(" ".join("%s:%d" % kv for kv in sorted(c.items())))')
    [ "$got" = "E_TRAIT_METHOD_SIGNATURE:4" ] || { echo "FAIL: negws (strict stub $st): got '$got': $out" >&2; exit 1; }
  done
}

# neg_refused <file> <count>: rejected at the declaration, and nothing builds.
neg_refused() {
  expect_codes "$1.pion" "E_TRAIT_METHOD_SIGNATURE:$2"
  if "$PIONC" build -o "$TMP_DIR/neg.$1.bin" "$HERE/neg/$1.pion" > /dev/null 2>&1 || [ -e "$TMP_DIR/neg.$1.bin" ]; then
    echo "FAIL: neg/$1.pion must not build" >&2
    exit 1
  fi
}

# 3. Lean extraction: an omitted `opt?` is `Option.none`, a passed one
# `Option.some`, with named reordering, through the bound's dictionary and the
# impl call.
lean_checks() {
  "$PIONC" extract-lean --out "$TMP_DIR/lean_out" "$TMP_DIR/lean" > /dev/null
  FUNS="$TMP_DIR/lean_out/Lv/Funs.lean"
  for want in 'inst_T_Score.score a (_root_.Option.none : (_root_.Option _root_.Aeneas.Std.I32)) 8#i32' \
    'inst_T_Score.score a (_root_.Option.some 1#i32 : (_root_.Option _root_.Aeneas.Std.I32)) 8#i32' \
    '_root_.lv.Pt.Insts.Score.score p (_root_.Option.some 2#i32 : (_root_.Option _root_.Aeneas.Std.I32)) 3#i32'; do
    grep -qF "$want" "$FUNS" || { echo "FAIL: extract-lean lacks '$want':" >&2; cat "$FUNS" >&2; exit 1; }
  done
}

# The checks are independent: run them as lanes of at most min(cpus, 8)
# processes, each failing on its own (exit code file), then report every
# failed lane's log.
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
[ "$JOBS" -gt 8 ] && JOBS=8
LANES=""
lane() {
  ln="$1"
  shift
  LANES="$LANES $ln"
  # (Not `( ... ) && ...`: `set -e` is ignored inside an AND-OR list.)
  (
    ( set -e; "$@" ) > "$TMP_DIR/lane.$ln.log" 2>&1
    echo $? > "$TMP_DIR/lane.$ln.rc"
  ) &
  RUNNING=$((RUNNING + 1))
  if [ "$RUNNING" -ge "$JOBS" ]; then
    wait
    RUNNING=0
  fi
}
RUNNING=0
cp -R "$HERE/single" "$HERE/ws" "$HERE/lean" "$HERE/none_const" "$HERE/negws" "$TMP_DIR/"
TARGETS=native
command -v node >/dev/null 2>&1 && TARGETS="$TARGETS wasm"
[ "$HAVE_ASAN" = "1" ] && TARGETS="$TARGETS asan"
# The longest lanes (failed builds) first.
for f in default_type default_hygiene world_value world_value2 io_nocap io_world_arg scope_undefined cb_cycle io_chain \
  receiver impl_extra_default impl_rename; do
  case "$f" in
    io_chain | default_hygiene) n=2 ;;
    impl_rename) n=3 ;;
    receiver) n=7 ;;
    *) n=1 ;;
  esac
  lane "neg.$f" neg_refused "$f" "$n"
done
lane negws neg_workspace
lane neg neg_checks
lane lean lean_checks
# 1. single package, cross-package workspace, and a package constant named
# `None` (never an omitted `opt?`).
for t in $TARGETS; do
  lane "single.$t" parity single "$TMP_DIR/single/main.pion" "$HERE/single/expected.txt" "$t"
  lane "ws.$t" parity ws "$TMP_DIR/ws/app" "$HERE/ws/expected.txt" "$t"
  lane "none_const.$t" parity none_const "$TMP_DIR/none_const/main.pion" "$HERE/none_const/expected.txt" "$t"
done
wait
FAILED=0
for ln in $LANES; do
  if [ "$(cat "$TMP_DIR/lane.$ln.rc" 2>/dev/null)" != "0" ]; then
    echo "FAIL: p_trait_method_defaults lane $ln:" >&2
    cat "$TMP_DIR/lane.$ln.log" >&2
    FAILED=1
  fi
done
[ "$FAILED" = "0" ] || exit 1

echo "[SUMMARY] p_trait_method_defaults: single + 3-package workspace native/wasm32 dev+release$( [ "$HAVE_ASAN" = "1" ] && echo " + ASan/LSan") parity, 19 fail-closed fixtures (10 with trait defaults, 3 impl-rule ones unbuildable, an imported trait's impl), query defs, extract-lean opt?"
echo "PASS: p_trait_method_defaults"
