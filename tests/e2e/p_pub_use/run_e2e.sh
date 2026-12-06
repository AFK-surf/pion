#!/bin/sh
# Explicit single-symbol re-exports `pub use alias::Symbol [as ExportName]`.
#   shapes (defines) <- facade (`pub use shapes::*Symbol*`) <- app_lib (imports
#   only `facade`, re-exports a re-export) <- app (imports only `app_lib`).
# Verifies:
#   1. app prints expected.txt under default PIR, `PION_PIR=0`, `--release` and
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

STUB="$(grep -l '^pub use shapes::Shape as Figure$' "$PION_CACHE_DIR"/sig/*.pionstub || true)"
[ -n "$STUB" ] || { echo "FAIL: p_pub_use facade .pionstub lacks its pub use lines" >&2; exit 1; }
SIG="$(grep -l '^use facade::Figure as Shape2$' "$PION_CACHE_DIR"/sig/*.pionsig || true)"
[ -n "$SIG" ] || { echo "FAIL: p_pub_use app_lib .pionsig lacks its use entries" >&2; exit 1; }
if grep -l '@canon' "$PION_CACHE_DIR"/sig/*.pionstub "$PION_CACHE_DIR"/sig/*.pionsig >/dev/null 2>&1; then
  echo "FAIL: p_pub_use canonical rewrite leaked into .pionstub/.pionsig" >&2
  exit 1
fi

# 3. Zero wrappers: every call goes to the canonical `shapes` symbol.
python3 -E - "$PION_CACHE_DIR" <<'PYEOF'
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

PION_PIR=0 "$PIONC" build -o "$TMP_DIR/app_legacy" "$P/app"
"$TMP_DIR/app_legacy" > "$TMP_DIR/legacy.txt"
check_out "native PION_PIR=0" "$TMP_DIR/legacy.txt"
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
echo "p_pub_use fmt/lint/query ok"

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
neg identity E_TYPE_MISMATCH "shapes::Point" 'import "facade"

///|
pub fn g(p : facade::Point) -> facade::Figure {
  p
}'
echo "p_pub_use: all ok"
