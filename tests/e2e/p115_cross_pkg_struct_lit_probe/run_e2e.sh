#!/bin/sh
# P115: the codegen type probe resolves a cross-package struct literal
# (`paint::Glass::{ .. }`, `{ ..base }`, `paint::Box::{ ..b }`) to the same
# canonical package id as the emitter (compiler/src/core/qbe.pion
# `qbe_resolve_struct_lit_name`), so a method called on a `match` / `if` of such
# literals gets the symbol its package exports.
# Verifies, in dev & --release:
#   1. The SSA of every package (app, thin, mid, lg, paint, other) uses a canonical
#      package id in each method symbol, never the alias (`$pion_pkg_paint_m_*`,
#      `$pion_pkg_pt_m_*`).
#   2. Native and Wasm32 dev & --release link and print expected.txt. `app`
#      imports another package under the alias `paint`, so `lg`'s generic body
#      instantiated there must not resolve through the caller's aliases;
#      `thin` instantiates `lg` generics without importing `lg` or `paint`.
#   3. `shadow`: the workspace root package `paint` (canonical id `paint`, results
#      + 1000) and `paint2` (also named `paint`, id `paint__<8hex>`) have the same
#      structs. `app` imports the former as `paint` and instantiates `lg`, whose
#      `paint` is the latter; `app2` imports the former as `rootp` and the latter
#      as `paint`. An alias always means the package its own source imports,
#      for struct literals, struct / enum types and enum paths.
#   4. E159: `lg::with_lock[T]` names `paint::Reactor[Int]` (a `Mutex` and a `Map`)
#      through `lg`'s alias in its body; `lg`, `mid` (no `paint` import) and `app`
#      (whose `paint` is `other`) all instantiate it; in `shadow`, `lg`'s `paint` is
#      `paint2` while `app`'s `paint` is the root package, whose canonical id is
#      `paint` and whose own `Reactor` holds neither. Every package defines each
#      instance with one signature returning through `%__sret`, so the linked
#      programs print their `lock` lines whichever copy the linker keeps.
#   6. E160: `PION_VERIFY_MONO_CANON=1` checks the shared (`export` / `weak`)
#      functions of the units one native binary links against each other before
#      linking, for `build`, `test` and `bench`: on a warm CAS built without kept
#      SSA it re-emits the SSA and passes; with `lg`'s cached SSA of
#      `with_lock__mono_Unit` turned into a boxed return, or only its `%__sret`
#      renamed, it fails naming the symbol, both units and both signatures (the
#      objects and cached binaries untouched); differing file-local functions are
#      not compared, and test binaries that link different dependencies (whose C
#      exports of one name differ) are checked each on its own.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
DIR="$ROOT_DIR/tests/e2e/p115_cross_pkg_struct_lit_probe"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
cp -R "$DIR" "$TMP_DIR/p115"
PKGS="$TMP_DIR/p115"

# scan <ssa files dir> <label>: every `.ssa` the build produced, per package.
scan() {
  python3 -SE - "$1" "$2" <<'PYEOF'
import pathlib, re, sys
label = sys.argv[2]
refs, pkgs = [], set()
for p in sorted(pathlib.Path(sys.argv[1]).rglob('*.ssa')):
    found = re.findall(r'\$(pion_pkg_(\w+?)_m_(?:Glass|Box|Slab)__\w+)', p.read_text())
    refs += found
    pkgs |= {pkg for _, pkg in found}
# Canonical id `paint__<8hex>`, mangled `0L<len>_paint_u_u<8hex>`.
canon = re.compile(r'0L\d+_(\w+)_u_u[0-9a-f]{8}')
bad = sorted({s for s, pkg in refs if not canon.fullmatch(pkg)})
if bad:
    raise SystemExit(f"FAIL: p115 {label}: non-canonical method symbols {bad}")
names = {canon.fullmatch(pkg).group(1) for pkg in pkgs}
if names != {'paint', 'other', 'lg'}:
    raise SystemExit(f"FAIL: p115 {label}: method symbols of packages {sorted(names)}, want lg, paint and other")
PYEOF
  echo "p115 $2 ok"
}

# lock_abi <ssa files dir> <label>: E159. Every `with_lock__mono_Unit` instance (main
# `lg`, shadow `lg`) is defined by each package that instantiates it, all copies with
# one signature returning through `%__sret`; main `lg`'s by `lg`, `mid` and `app`.
lock_abi() {
  python3 -SE - "$1" "$2" <<'PYEOF'
import pathlib, re, sys, collections
label = sys.argv[2]
defs = collections.defaultdict(list)
for p in sorted(pathlib.Path(sys.argv[1]).rglob('*.ssa')):
    for m in re.finditer(r'^[^\n]*?(function [^\n]*?\$(pion_pkg_\w+?_fn_with_lock__mono_Unit)\([^\n]*)$', p.read_text(), re.M):
        defs[m.group(2)].append((p.name, m.group(1)))
counts = sorted(len({f for f, _ in v}) for v in defs.values())
if len(defs) != 2 or counts[0] < 2 or counts[1] < 3:
    raise SystemExit(f"FAIL: p115 {label}: with_lock__mono_Unit copies per symbol {dict((s, len(v)) for s, v in defs.items())}, want 2 symbols, >= 2 and >= 3 packages")
for sym, v in defs.items():
    sigs = {sig for _, sig in v}
    if len(sigs) != 1 or '%__sret' not in next(iter(sigs)):
        raise SystemExit(f"FAIL: p115 {label}: {sym} ABIs differ or box: {sorted(sigs)}")
PYEOF
  echo "p115 $2 ok"
}

# check <label> <output> [expected]
check() {
  WANT="${3:-$DIR/expected.txt}"
  if ! cmp -s "$WANT" "$2"; then
    diff -u "$WANT" "$2" >&2 || :
    echo "FAIL: p115 $1 output mismatch" >&2
    exit 1
  fi
  echo "p115 $1 ok"
}

for MODE in dev release; do
  FLAG=""
  [ "$MODE" = dev ] || FLAG="--release"
  export PION_CACHE_DIR="$TMP_DIR/cas_$MODE"
  mkdir -p "$PION_CACHE_DIR"
  for APP in app thin; do
    PION_KEEP_NATIVE_SSA=1 "$PIONC" build $FLAG -o "$TMP_DIR/${APP}_$MODE" "$PKGS/$APP"
  done
  scan "$PION_CACHE_DIR" "ssa $MODE"
  "$TMP_DIR/app_$MODE" > "$TMP_DIR/native.$MODE.txt"
  "$TMP_DIR/thin_$MODE" >> "$TMP_DIR/native.$MODE.txt"
  check "native $MODE" "$TMP_DIR/native.$MODE.txt"
  if command -v node >/dev/null 2>&1; then
    : > "$TMP_DIR/wasm.$MODE.txt"
    for APP in app thin; do
      "$PIONC" build $FLAG --target wasm32 -o "$TMP_DIR/${APP}_$MODE.wasm" "$PKGS/$APP"
      node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/${APP}_$MODE.wasm" >> "$TMP_DIR/wasm.$MODE.txt"
    done
    check "wasm32 $MODE" "$TMP_DIR/wasm.$MODE.txt"
  else
    echo "NOTE: p115 wasm32 $MODE skipped (node not found)"
  fi
  for APP in app app2; do
    OUT="$TMP_DIR/shadow_${APP}_$MODE"
    PION_KEEP_NATIVE_SSA=1 "$PIONC" build $FLAG -o "$OUT" "$PKGS/shadow/$APP"
    "$OUT" > "$OUT.txt"
    check "shadow $APP native $MODE" "$OUT.txt" "$DIR/shadow/$APP/expected.txt"
    if command -v node >/dev/null 2>&1; then
      "$PIONC" build $FLAG --target wasm32 -o "$OUT.wasm" "$PKGS/shadow/$APP"
      node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$OUT.wasm" > "$OUT.wasm.txt"
      check "shadow $APP wasm32 $MODE" "$OUT.wasm.txt" "$DIR/shadow/$APP/expected.txt"
    fi
  done
  lock_abi "$PION_CACHE_DIR" "lock abi $MODE"
done
# 5. `app2`'s `paint` is `paint2`: names only the root package declares are unknown.
export PION_CACHE_DIR="$TMP_DIR/cas_neg"
mkdir -p "$PION_CACHE_DIR"
# neg <label> <statement> <name the diagnostic must mention>
neg() {
  printf 'import "paint"\nimport "rootp"\n\npub fn main(world : World) -> Int {\n  let r = rootp::RootOnly::{ n: 1 }\n  let o = rootp::RootKind::origin()\n  let g = paint::glass(1)\n  io_println(world, "\\{r.n} \\{o} \\{g.blur}")\n  %s\n  0\n}\n' \
    "$2" > "$PKGS/shadow/app2/src/main.pion"
  if "$PIONC" build -o "$TMP_DIR/neg" "$PKGS/shadow/app2" > "$TMP_DIR/neg.out" 2>&1; then
    echo "FAIL: p115 neg $1 compiled" >&2
    exit 1
  fi
  if ! { grep -q '"code":"E_' "$TMP_DIR/neg.out" && grep -qF "$3" "$TMP_DIR/neg.out"; }; then
    cat "$TMP_DIR/neg.out" >&2
    echo "FAIL: p115 neg $1: no diagnostic mentions $3" >&2
    exit 1
  fi
  echo "p115 neg $1 ok"
}
# Same source without the offending name must build, so `neg` fails for the name.
printf 'import "paint"\nimport "rootp"\n\npub fn main(world : World) -> Int {\n  let r = rootp::RootOnly::{ n: 1 }\n  let o = rootp::RootKind::origin()\n  let g = paint::glass(1)\n  io_println(world, "\\{r.n} \\{o} \\{g.blur}")\n  0\n}\n' \
  > "$PKGS/shadow/app2/src/main.pion"
"$PIONC" build -o "$TMP_DIR/neg" "$PKGS/shadow/app2"
CTRL_OUT=$("$TMP_DIR/neg")
[ "$CTRL_OUT" = "1 83 1" ] || { echo "FAIL: p115 neg control output" >&2; exit 1; }
neg annotated-literal 'let x : paint::RootOnly = paint::RootOnly::{ n: 87 }' paint::RootOnly
neg literal 'let x = paint::RootOnly::{ n: 87 }' paint::RootOnly
neg type 'let x : paint::RootOnly = r' paint::RootOnly
neg enum-type 'let x : paint::RootKind = rootp::RootKind::Root' paint::RootKind
neg enum-path 'let x = paint::RootKind::Root' paint::RootKind
neg static-call 'let x = paint::RootKind::origin()' paint::RootKind::origin
neg static-value 'let f = paint::RootKind::origin
  let x = f()' paint::RootKind::origin
# 6. E160 (see the header).
export PION_CACHE_DIR="$TMP_DIR/cas_e160"
mkdir -p "$PION_CACHE_DIR"
printf 'test "e160 mid lock" {\n  debug_assert(mid_lock("t").length() > 0, "lock")\n}\n' > "$PKGS/mid/src/e160_test.pion"
printf 'bench "e160 bench lock" {\n  bench_loop {\n    black_box(mid_lock("b"))\n  }\n}\n' > "$PKGS/mid/src/e160_bench.pion"
env -u PION_VERIFY_MONO_CANON -u PION_KEEP_NATIVE_SSA "$PIONC" build -o "$TMP_DIR/e160_plain" "$PKGS/app"
env -u PION_VERIFY_MONO_CANON -u PION_KEEP_NATIVE_SSA "$PIONC" test "$PKGS/mid"
if [ -n "$(find "$PION_CACHE_DIR" -name '*.ssa' -path '*/ssa/*')" ]; then
  echo "FAIL: p115 e160: SSA kept without PION_VERIFY_MONO_CANON" >&2
  exit 1
fi
env PION_VERIFY_MONO_CANON=1 "$PIONC" build -o "$TMP_DIR/e160_app" "$PKGS/app"
env PION_VERIFY_MONO_CANON=1 "$PIONC" test "$PKGS/mid"
# Cold, then warm (cached bench binary).
for RUN in cold warm; do
  env PION_VERIFY_MONO_CANON=1 "$PIONC" bench --iters 1 --samples 1 "$PKGS/mid" > /dev/null
done
"$TMP_DIR/e160_app" > "$TMP_DIR/e160_app.txt"
"$TMP_DIR/app_dev" > "$TMP_DIR/e160_want.txt"
check "e160 verified build" "$TMP_DIR/e160_app.txt" "$TMP_DIR/e160_want.txt"
for C in bad sret local; do
  cp -R "$PION_CACHE_DIR" "$TMP_DIR/cas_e160_$C"
done
# e160_edit <cas> abi|sret|local: `abi` boxes `lg`'s own `with_lock__mono_Unit`
# (the one `mid`'s test and bench link); `sret` only renames its `%__sret`
# parameter (same return and parameter types); `local` gives two units a
# file-local `$e160_local_only` of different signatures.
e160_edit() {
  python3 -SE - "$1" "$2" <<'PYEOF'
import pathlib, re, sys
files = sorted(pathlib.Path(sys.argv[1], 'ssa').glob('*.ssa'))
lock = re.compile(r'^(weak function )(\$pion_pkg_0L\d+_lg_u_u[0-9a-f]{8}_fn_with_lock__mono_Unit)\(l %__sret, ', re.M)
def own(pkg):
    # The kept SSA of package `pkg` (dev and, after `bench`, release): the
    # files exporting its own functions.
    mine = re.compile(r'^export function [^\n]*\$pion_pkg_0L\d+_' + pkg + r'_u_u[0-9a-f]{8}_fn_\w+\(', re.M)
    found = [p for p in files if mine.search(p.read_text()) and lock.search(p.read_text())]
    if len(found) not in (1, 2):
        raise SystemExit(f"FAIL: p115 e160: {len(found)} SSA files of {pkg} define with_lock__mono_Unit")
    return found
if sys.argv[2] in ('abi', 'sret'):
    new = r'\1l \2(l %e160_p, ' if sys.argv[2] == 'abi' else r'\1\2(l %e160_r, '
    for lg in own('lg'):
        lg.write_text(lock.sub(new, lg.read_text(), count=1))
else:
    for p, sig in [(p, 'l %a') for p in own('lg')] + [(p, 'w %a, w %b') for p in own('mid')]:
        p.write_text(p.read_text() + f"function $e160_local_only({sig}) {{\n@start\n  ret\n}}\n")
PYEOF
}
for C in bad sret local; do
  e160_edit "$TMP_DIR/cas_e160_$C" "$([ "$C" = bad ] && echo abi || echo "$C")"
done
# e160_fail <label> <pionc args...>: fails naming the mismatch of with_lock__mono_Unit.
e160_fail() {
  E160_LABEL="$1"
  shift
  if env PION_VERIFY_MONO_CANON=1 "$PIONC" "$@" > "$TMP_DIR/e160_bad.out" 2>&1; then
    echo "FAIL: p115 e160: $E160_LABEL passed with a mismatched with_lock__mono_Unit" >&2
    exit 1
  fi
  if ! { grep -q 'PION_VERIFY_MONO_CANON cross-unit ABI mismatch' "$TMP_DIR/e160_bad.out" &&
    grep -q 'with_lock__mono_Unit' "$TMP_DIR/e160_bad.out"; }; then
    cat "$TMP_DIR/e160_bad.out" >&2
    echo "FAIL: p115 e160: $E160_LABEL failed without naming the mismatch" >&2
    exit 1
  fi
  echo "p115 e160 $E160_LABEL ok"
}
export PION_CACHE_DIR="$TMP_DIR/cas_e160_bad"
e160_fail "abi mismatch build" build -o "$TMP_DIR/e160_bad" "$PKGS/app"
e160_fail "abi mismatch test" test "$PKGS/mid"
e160_fail "abi mismatch bench (cached binary)" bench --iters 1 --samples 1 "$PKGS/mid"
e160_fail "abi mismatch bench (again)" bench --iters 1 --samples 1 "$PKGS/mid"
export PION_CACHE_DIR="$TMP_DIR/cas_e160_sret"
e160_fail "sret-only mismatch build" build -o "$TMP_DIR/e160_sret" "$PKGS/app"
if ! { grep -q 'lg__[0-9a-f]* has `void(l,l,l,l)`' "$TMP_DIR/e160_bad.out" &&
  grep -q '[a-z]* has `void(sret:l,l,l,l)`' "$TMP_DIR/e160_bad.out"; }; then
  cat "$TMP_DIR/e160_bad.out" >&2
  echo "FAIL: p115 e160: sret-only mismatch does not name both units and signatures" >&2
  exit 1
fi
export PION_CACHE_DIR="$TMP_DIR/cas_e160_local"
env PION_VERIFY_MONO_CANON=1 "$PIONC" build -o "$TMP_DIR/e160_local" "$PKGS/app"
echo "p115 e160 file-local ok"
# Each test binary is checked on its own: `ta` links only `dep_a`, `tb` only
# `dep_b`, whose `e160_cb` C exports differ; testing both at once passes.
E160_WS="$TMP_DIR/e160_ws"
for P in dep_a dep_b ta tb; do
  mkdir -p "$E160_WS/$P/src"
done
printf '[workspace]\nmembers = ["dep_a", "dep_b", "ta", "tb"]\n' > "$E160_WS/pion.toml"
for P in dep_a dep_b; do
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$P" > "$E160_WS/$P/pion.toml"
done
printf 'pub extern "C" fn e160_cb(x : Int) -> Int {\n  x + 1\n}\n\npub fn a(x : Int) -> Int {\n  unsafe { e160_cb(x) }\n}\n' > "$E160_WS/dep_a/src/lib.pion"
printf 'pub extern "C" fn e160_cb(x : Double, y : Double) -> Double {\n  x + y\n}\n\npub fn b(x : Double) -> Double {\n  unsafe { e160_cb(x, 1.0) }\n}\n' > "$E160_WS/dep_b/src/lib.pion"
for P in ta tb; do
  D="dep_$(printf '%s' "$P" | cut -c2)"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\n%s = { path = "../%s" }\n' "$P" "$D" "$D" > "$E160_WS/$P/pion.toml"
done
printf 'import "dep_a"\n\npub fn ta() -> Int {\n  dep_a::a(1)\n}\n\ntest "ta" {\n  debug_assert(ta() == 2, "ta")\n}\n' > "$E160_WS/ta/src/lib.pion"
printf 'import "dep_b"\n\npub fn tb() -> Double {\n  dep_b::b(1.0)\n}\n\ntest "tb" {\n  debug_assert(tb() == 2.0, "tb")\n}\n' > "$E160_WS/tb/src/lib.pion"
export PION_CACHE_DIR="$TMP_DIR/cas_e160_ws"
mkdir -p "$PION_CACHE_DIR"
env PION_VERIFY_MONO_CANON=1 "$PIONC" test "$E160_WS" > "$TMP_DIR/e160_ws.out" 2>&1 || {
  cat "$TMP_DIR/e160_ws.out" >&2
  echo "FAIL: p115 e160: separate test binaries rejected" >&2
  exit 1
}
if ! { grep -q 'ta::ta \.\.\. ok' "$TMP_DIR/e160_ws.out" && grep -q 'tb::tb \.\.\. ok' "$TMP_DIR/e160_ws.out"; }; then
  cat "$TMP_DIR/e160_ws.out" >&2
  echo "FAIL: p115 e160: ta and tb did not both run" >&2
  exit 1
fi
echo "p115 e160 separate test binaries ok"
echo "[SUMMARY] p115_cross_pkg_struct_lit_probe: OK"
