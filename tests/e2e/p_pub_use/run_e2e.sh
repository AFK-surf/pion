#!/bin/sh
# Explicit single-symbol re-exports `pub use alias::Symbol [as ExportName]`.
#   shapes (defines) <- facade (`pub use shapes::*Symbol*`) <- app_lib (imports
#   only `facade`, re-exports a re-export) <- app (imports only `app_lib`).
# Verifies:
#   1. app prints expected.txt under Native dev, `--release` and
#      Wasm32 (struct literals + spreads, static methods, `#into`, named/optional
#      args, generic fns, consts, enum ctors + patterns + `.Case`, trait bounds,
#      `impl facade::Area for Local`, nominal identity with `shapes::Point`).
#   2. Cold vs hot CAS and `PION_STRICT_STUB=1` (deps from `.pionstub`) build the
#      same binary; the stub replays `pub use` lines and `.pionsig` lists them.
#   3. No wrappers: the app's SSA calls `shapes` symbols, never `facade`/`app_lib` ones.
#   4. `pionc fmt --check`, `pionc lint` (no L_UNUSED_IMPORT for an import only a
#      `pub use` uses), `pionc query defs` kind `use`.
#   5. Negative `pionc check`s: glob / bare `use`, private, unknown, duplicate,
#      unimported alias, and re-exports staying one-directional.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p_pub_use"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
cp -R "$DIR" "$TMP_DIR/pkgs"
P="$TMP_DIR/pkgs"
WANT="$DIR/expected.txt"

check_out() {
  if ! cmp -s "$WANT" "$2"; then
    diff -u "$WANT" "$2" >&2 || :
    echo "FAIL: p_pub_use $1 output mismatch" >&2
    exit 1
  fi
  echo "p_pub_use $1 ok"
}

# 1 + 2. Backends, cold/hot CAS, strict stubs.
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
PION_KEEP_NATIVE_SSA=1 "$PIONC" build -o "$TMP_DIR/app_cold" "$P/app"
"$TMP_DIR/app_cold" > "$TMP_DIR/pir.txt"
check_out "native pir" "$TMP_DIR/pir.txt"
# Same executable. On Darwin `ld` gives every link a new LC_UUID and a CAS hit
# re-signs the binary, so there the check is the program output instead.
same_bin() {
  if [ "$(uname -s)" = "Darwin" ]; then
    "$TMP_DIR/$2" > "$TMP_DIR/$2.txt"
    cmp -s "$TMP_DIR/pir.txt" "$TMP_DIR/$2.txt"
  else
    cmp -s "$TMP_DIR/$1" "$TMP_DIR/$2"
  fi
}
"$PIONC" build -o "$TMP_DIR/app_hot" "$P/app"
same_bin app_cold app_hot || { echo "FAIL: p_pub_use cold/hot CAS binaries differ" >&2; exit 1; }
PION_STRICT_STUB=1 "$PIONC" build -o "$TMP_DIR/app_stub" "$P/app"
same_bin app_cold app_stub || { echo "FAIL: p_pub_use strict-stub binary differs" >&2; exit 1; }
STRICT="$(PION_STRICT_STUB=1 "$PIONC" check --json "$P/app")"
printf '%s' "$STRICT" | grep -q '"ok":true' || { echo "FAIL: p_pub_use strict-stub check: $STRICT" >&2; exit 1; }
echo "p_pub_use cold/hot/strict-stub ok"

STUB="$(grep -l '^pub use __pion_rx_[0-9]*::Shape as Figure$' "$PION_CACHE_DIR"/sig/*.pionstub || true)"
[ -n "$STUB" ] || { echo "FAIL: p_pub_use facade .pionstub lacks its pub use lines" >&2; exit 1; }
SIG="$(grep -l '^use facade::Figure as Shape2$' "$PION_CACHE_DIR"/sig/*.pionsig || true)"
[ -n "$SIG" ] || { echo "FAIL: p_pub_use app_lib .pionsig lacks its use entries" >&2; exit 1; }
if grep -l '@canon' "$PION_CACHE_DIR"/sig/*.pionstub "$PION_CACHE_DIR"/sig/*.pionsig >/dev/null 2>&1; then
  echo "FAIL: p_pub_use canonical rewrite leaked into .pionstub/.pionsig" >&2
  exit 1
fi

# 3. Zero wrappers: every call goes to the canonical `shapes` symbol.
python3 -SE - "$PION_CACHE_DIR" <<'PYEOF'
import pathlib, re, sys
ssa = "\n".join(p.read_text() for p in pathlib.Path(sys.argv[1]).rglob('*.ssa'))
if not ssa:
    raise SystemExit("FAIL: p_pub_use no SSA kept")
for want in ("_fn_pure_add", "_m_Point__new", "_fn_scale", "_fn_total"):
    if not re.search(r'\$pion_pkg_\w*shapes\w*' + want, ssa):
        raise SystemExit(f"FAIL: p_pub_use no canonical shapes call `{want}`")
bad = sorted(set(re.findall(r'\$pion_pkg_\w*(?:facade|app_lib)\w*_(?:fn_(?:pure_add|scale|total|head|point_len)|m_(?:Point|Figure|Shape2|P)__\w+)', ssa)))
if bad:
    raise SystemExit(f"FAIL: p_pub_use re-export wrapper symbols {bad}")
PYEOF
echo "p_pub_use zero-wrapper ssa ok"

"$PIONC" build --release -o "$TMP_DIR/app_rel" "$P/app"
"$TMP_DIR/app_rel" > "$TMP_DIR/rel.txt"
check_out "native --release" "$TMP_DIR/rel.txt"
if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = dev ] || FLAG="--release"
    "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/app_$MODE.wasm" "$P/app"
    node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app_$MODE.wasm" > "$TMP_DIR/wasm_$MODE.txt"
    check_out "wasm32 $MODE" "$TMP_DIR/wasm_$MODE.txt"
  done
else
  echo "p_pub_use wasm32 skipped (no node)"
fi

# 4. fmt / lint / query.
FMT="$("$PIONC" fmt --check --json "$P/shapes" "$P/facade" "$P/app_lib" "$P/app")"
printf '%s' "$FMT" | grep -q '"ok":true' || { echo "FAIL: p_pub_use fmt --check: $FMT" >&2; exit 1; }
for K in shapes facade app_lib app; do
  LINT="$("$PIONC" lint --json "$P/$K")"
  printf '%s' "$LINT" | grep -q '"ok":true' || { echo "FAIL: p_pub_use lint $K: $LINT" >&2; exit 1; }
done
mkdir -p "$P/only_use/src"
printf '[package]\nname = "only_use"\nversion = "0.1.0"\n\n[dependencies]\nshapes = { path = "../shapes" }\n' > "$P/only_use/pion.toml"
printf '///| Re-export-only facade.\nimport "shapes"\n\npub use shapes::Point\n' > "$P/only_use/src/lib.pion"
LINT="$("$PIONC" lint --json "$P/only_use")"
if printf '%s' "$LINT" | grep -q 'L_UNUSED_IMPORT'; then
  echo "FAIL: p_pub_use import used only by pub use flagged: $LINT" >&2
  exit 1
fi
DEFS="$("$PIONC" query defs --json "$P/facade")"
printf '%s' "$DEFS" | grep -q '"name":"Figure","kind":"use","pub":true' || { echo "FAIL: p_pub_use query defs: $DEFS" >&2; exit 1; }
AN="$("$PIONC" query analyze --json "$P/app_lib")"
printf '%s' "$AN" | grep -q '"name":"facade::Area::Sq::area"' || { echo "FAIL: p_pub_use query analyze impl name: $AN" >&2; exit 1; }
if printf '%s' "$AN" | grep -q '@canon'; then
  echo "FAIL: p_pub_use query analyze leaks @canon: $AN" >&2
  exit 1
fi
echo "p_pub_use fmt/lint/query ok"

# 4b. Two files of one package bind the same alias to different packages: both
#     re-exports AND direct `dep::*` references (distinct struct layouts, pub
#     fn params, generic helpers) keep their targets across cold/hot/strict-stub
#     and wasm32 builds.
mk_pkg() {
  mkdir -p "$P/$1/src"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n%b' "$1" "$2" > "$P/$1/pion.toml"
}
mk_pkg pa ""
printf '///|\npub struct T {\n  pub x : Int\n}\n\n///|\npub fn shared() -> Int {\n  111\n}\n\n///|\npub fn compute(x : Int) -> Int {\n  x + 1\n}\n' > "$P/pa/src/lib.pion"
mk_pkg pb ""
printf '///|\npub struct T {\n  pub tag : String\n  pub y : Int\n}\n\n///|\npub fn shared() -> Int {\n  222\n}\n\n///|\npub fn compute(x : Int) -> String {\n  x.to_string()\n}\n' > "$P/pb/src/lib.pion"
DEPS='\n[dependencies]\npa = { path = "../pa" }\npb = { path = "../pb" }\n'
mk_pkg multi "$DEPS"
printf 'import "pa" as dep\n\npub use dep::shared as from_a\n\n///|\npub fn use_a(t : dep::T) -> Int {\n  t.x + dep::shared()\n}\n\n///|\npub fn wrap_a[U](u : U) -> Int {\n  let _ = u\n  dep::shared()\n}\n\n///|\npub fn m1() -> Int {\n  1\n}\n\n///|\npub fn m2() -> Int {\n  2\n}\n' > "$P/multi/src/a.pion"
printf 'import "pb" as dep\n\npub use dep::shared as from_b\n\n///|\npub fn use_b(t : dep::T) -> String {\n  t.tag + ":" + (t.y + dep::shared()).to_string()\n}\n\n///|\npub fn wrap_b[U](u : U) -> Int {\n  let _ = u\n  dep::shared()\n}\n\n///|\npub fn m3() -> Int {\n  3\n}\n\n///|\npub fn m4() -> Int {\n  4\n}\n' > "$P/multi/src/b.pion"
mk_pkg multi_app '\n[dependencies]\npa = { path = "../pa" }\npb = { path = "../pb" }\nmulti = { path = "../multi" }\n'
printf 'import "pa"\nimport "pb"\nimport "multi"\n\n///|\npub fn main(world : World) -> Int {\n  let a = pa::T::{ x: 5 }\n  let b = pb::T::{ tag: "pb", y: 7 }\n  io_println(world, multi::from_a().to_string() + " " + multi::from_b().to_string() + " " + multi::use_a(a).to_string() + " " + multi::use_b(b) + " " + multi::wrap_a(1).to_string() + " " + multi::wrap_b("ok").to_string())\n  0\n}\n' > "$P/multi_app/src/main.pion"
WANT_MULTI="111 222 116 pb:229 111 222"
for MODE in cold hot strict; do
  if [ "$MODE" = strict ]; then
    # Touch consumer source so strict mode actually re-typechecks & compiles
    # against `multi`'s `.pionstub` instead of hitting `multi_app`'s own cache.
    printf '\n// force strict-stub rebuild\n' >> "$P/multi_app/src/main.pion"
    STRICT_MULTI="$(PION_STRICT_STUB=1 "$PIONC" check --json "$P/multi_app")"
    printf '%s' "$STRICT_MULTI" | grep -q '"ok":true' || { echo "FAIL: p_pub_use same-alias multi-file strict check: $STRICT_MULTI" >&2; exit 1; }
    PION_STRICT_STUB=1 "$PIONC" build -o "$TMP_DIR/multi_$MODE" "$P/multi_app"
  else
    "$PIONC" build -o "$TMP_DIR/multi_$MODE" "$P/multi_app"
  fi
  GOT="$("$TMP_DIR/multi_$MODE")"
  [ "$GOT" = "$WANT_MULTI" ] || { echo "FAIL: p_pub_use same-alias multi-file $MODE printed '$GOT' (want '$WANT_MULTI')" >&2; exit 1; }
done
MULTI_STUBS="$(grep -l 'fn wrap_a' "$PION_CACHE_DIR"/sig/*.pionstub || true)"
[ -n "$MULTI_STUBS" ] || { echo "FAIL: p_pub_use same-alias multi-file expected non-empty .pionstub containing fn wrap_a" >&2; exit 1; }
for MULTI_STUB in $MULTI_STUBS; do
  grep -q 'import "pa" as __pion_al_' "$MULTI_STUB" || { echo "FAIL: multi .pionstub ($MULTI_STUB) missing disambiguated import \"pa\" as __pion_al_*" >&2; exit 1; }
  grep -q 'import "pb" as dep' "$MULTI_STUB" || { echo "FAIL: multi .pionstub ($MULTI_STUB) missing import \"pb\" as dep" >&2; exit 1; }
  if grep -q 'import "pa" as dep' "$MULTI_STUB"; then
    echo "FAIL: multi .pionstub ($MULTI_STUB) still contains colliding import \"pa\" as dep" >&2
    exit 1
  fi
done
if command -v node >/dev/null 2>&1; then
  PION_NO_WASM_OPT=1 "$PIONC" build --target wasm32 -o "$TMP_DIR/multi.wasm" "$P/multi_app"
  GOT_WASM="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/multi.wasm")"
  [ "$GOT_WASM" = "$WANT_MULTI" ] || { echo "FAIL: p_pub_use same-alias multi-file wasm32 printed '$GOT_WASM' (want '$WANT_MULTI')" >&2; exit 1; }
fi
echo "p_pub_use same-alias multi-file cold/hot/strict/wasm32 ok"

# 4c. Retargeting `import "pa" as dep` to `pb` changes the facade's signature:
#     a hot `pionc check` of the consumer must see the new (incompatible) type.
mk_pkg retarget "$DEPS"
printf 'import "pa" as dep\n\npub use dep::compute\n' > "$P/retarget/src/lib.pion"
mk_pkg retarget_app '\n[dependencies]\nretarget = { path = "../retarget" }\n'
printf 'import "retarget"\n\n///|\npub fn f() -> Int {\n  retarget::compute(1) + 1\n}\n' > "$P/retarget_app/src/lib.pion"
OUT="$("$PIONC" check --json "$P/retarget_app")"
printf '%s' "$OUT" | grep -q '"ok":true' || { echo "FAIL: p_pub_use retarget before: $OUT" >&2; exit 1; }
printf 'import "pb" as dep\n\npub use dep::compute\n' > "$P/retarget/src/lib.pion"
set +e
OUT="$("$PIONC" check --json "$P/retarget_app" 2>&1)"
set -e
printf '%s' "$OUT" | grep -q '"code":"E_TYPE_MISMATCH"' || { echo "FAIL: p_pub_use hot check missed the retargeted re-export: $OUT" >&2; exit 1; }
echo "p_pub_use retarget hot check ok"

# 5. Negative checks.
neg() {
  LABEL="$1"; CODE="$2"; NEEDLE="$3"; SRC="$4"
  mkdir -p "$P/neg_$LABEL/src"
  printf '[package]\nname = "neg_%s"\nversion = "0.1.0"\n\n[dependencies]\nshapes = { path = "../shapes" }\nfacade = { path = "../facade" }\n' "$LABEL" > "$P/neg_$LABEL/pion.toml"
  printf '%s\n' "$SRC" > "$P/neg_$LABEL/src/lib.pion"
  set +e
  OUT="$("$PIONC" check --json "$P/neg_$LABEL" 2>&1)"
  set -e
  printf '%s' "$OUT" | grep -q "\"code\":\"$CODE\"" || { echo "FAIL: p_pub_use neg $LABEL expected $CODE: $OUT" >&2; exit 1; }
  printf '%s' "$OUT" | grep -q "$NEEDLE" || { echo "FAIL: p_pub_use neg $LABEL expected '$NEEDLE': $OUT" >&2; exit 1; }
  echo "p_pub_use neg $LABEL ok"
}
neg glob E_PARSE "glob" 'import "shapes"
pub use shapes::*'
neg bare E_PARSE "pub use pkg::Symbol" 'import "shapes"
use shapes::Point'
neg private E_PRIVATE_SYMBOL "secret" 'import "shapes"
pub use shapes::secret'
neg unknown E_TYPE_MISMATCH "no top-level symbol" 'import "shapes"
pub use shapes::Nope'
neg dup E_DUP_DEF "already defined" 'import "shapes"
pub use shapes::Point
pub struct Point {
  v : Int
}'
neg alias E_UNKNOWN_PACKAGE "is not a package imported" 'pub use shapes::Point'
neg oneway E_TYPE_MISMATCH "unknown type" 'import "shapes"
pub use shapes::Point as Pt

///|
pub fn g() -> Pt {
  shapes::Point::new(1, 1)
}'
neg privfield E_PRIVATE_FIELD "private field" 'import "facade"

///|
pub fn g() -> Int {
  facade::Secret::{ v: 1, w: 2 }.w
}'
neg attr E_PARSE "attributes are not allowed" 'import "shapes"

#no_io
pub use shapes::Point'
neg identity E_TYPE_MISMATCH "shapes::Point" 'import "facade"

///|
pub fn g(p : facade::Point) -> facade::Figure {
  p
}'

# 6. Wasm32 pub use compat-shell +0 B overhead: chained forwarding & 0-const
#    init_consts stubs must be eliminated completely, producing byte-identical
#    output to importing the target packages directly.
for mode in direct shells; do
  W="$P/wasm_$mode"
  mkdir -p "$W/ra/src" "$W/rb/src" "$W/app/src"
  printf '[package]\nname = "ra"\nversion = "0.1.0"\n' > "$W/ra/pion.toml"
  printf 'pub fn add1(x : Int) -> Int { x + 1 }\n' > "$W/ra/src/lib.pion"
  printf '[package]\nname = "rb"\nversion = "0.1.0"\n' > "$W/rb/pion.toml"
  printf 'pub let BASE : Array[Int] = [10, 20, 30]\npub fn get_base(i : Int) -> Int { BASE[i] }\n' > "$W/rb/src/lib.pion"
  if [ "$mode" = "direct" ]; then
    printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nra = { path = "../ra" }\nrb = { path = "../rb" }\n' > "$W/app/pion.toml"
    printf 'import "ra"\nimport "rb"\n\npub fn main(w : World) -> Int {\n  let _ = w\n  ra::add1(rb::get_base(1))\n}\n' > "$W/app/src/main.pion"
  else
    mkdir -p "$W/sh1/src" "$W/sh2/src"
    printf '[package]\nname = "sh1"\nversion = "0.1.0"\n\n[dependencies]\nra = { path = "../ra" }\nrb = { path = "../rb" }\n' > "$W/sh1/pion.toml"
    printf 'import "ra"\nimport "rb"\npub use ra::add1\npub use rb::get_base\n' > "$W/sh1/src/lib.pion"
    printf '[package]\nname = "sh2"\nversion = "0.1.0"\n\n[dependencies]\nsh1 = { path = "../sh1" }\n' > "$W/sh2/pion.toml"
    printf 'import "sh1"\npub use sh1::add1\npub use sh1::get_base\n' > "$W/sh2/src/lib.pion"
    printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nsh2 = { path = "../sh2" }\n' > "$W/app/pion.toml"
    printf 'import "sh2"\n\npub fn main(w : World) -> Int {\n  let _ = w\n  sh2::add1(sh2::get_base(1))\n}\n' > "$W/app/src/main.pion"
  fi
  # Compare code generation alone. The two source graphs have different manifests.
  PION_NO_WASM_OPT=1 "$PIONC" build --no-provenance --release --target wasm32 -o "$P/wasm_${mode}.wasm" "$W/app"
done
cmp "$P/wasm_direct.wasm" "$P/wasm_shells.wasm" || {
  echo "FAIL: p_pub_use wasm32 pub use shells diverged from direct ($(wc -c < "$P/wasm_direct.wasm") vs $(wc -c < "$P/wasm_shells.wasm") B)" >&2
  exit 1
}
PION_NO_WASM_OPT=1 "$PIONC" build --release --target wasm32 --wasm-names -o "$P/wasm_shells_named.wasm" "$P/wasm_shells/app"
if ! grep -a -qE '_rb_u_u[0-9a-f]+_init_consts' "$P/wasm_shells_named.wasm"; then
  echo "FAIL: p_pub_use wasm32 expected live rb init_consts symbol in --wasm-names output" >&2
  exit 1
fi
if grep -a -qE '_(sh[12]|ra)_u_u[0-9a-f]+_init_consts' "$P/wasm_shells_named.wasm"; then
  echo "FAIL: p_pub_use wasm32 left empty/forwarding init_consts stub in output" >&2
  exit 1
fi
echo "p_pub_use wasm32 compat-shell +0 B ok ($(wc -c < "$P/wasm_shells.wasm") B)"
echo "p_pub_use: all ok"
