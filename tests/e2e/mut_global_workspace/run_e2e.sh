#!/bin/sh
# Real multi-package workspace E2E for Issue #511:
# 1. Canonical hashed package IDs (plain import, `as` alias, `pub use` re-export, static method).
# 2. Same-CAS incremental `pionc check` invalidation when upstream adds/removes mut-global effect.
# 3. Cross-package custom `impl Eq` (`==`) and default-parameter omission vs explicit arg.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

BASE_DIR="$TMP_DIR/base"
MID_DIR="$TMP_DIR/mid"
APP_DIR="$TMP_DIR/app"
CAS_DIR="$TMP_DIR/cas"
COLD_CAS_1="$TMP_DIR/cas_cold1"
COLD_CAS_2="$TMP_DIR/cas_cold2"
mkdir -p "$BASE_DIR/src" "$MID_DIR/src" "$APP_DIR/src" "$CAS_DIR" "$COLD_CAS_1" "$COLD_CAS_2"

cat > "$BASE_DIR/pion.toml" <<'EOF'
[package]
name = "base"
version = "0.1.0"
EOF

cat > "$MID_DIR/pion.toml" <<EOF
[package]
name = "mid"
version = "0.1.0"

[dependencies]
base = { path = "$BASE_DIR" }
EOF

cat > "$APP_DIR/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
base = { path = "$BASE_DIR" }
mid = { path = "$MID_DIR" }
EOF

check_public_names() {
  _cpn_body=$(printf '%s\n' "$1" | strip_json_files)
  if printf '%s\n' "$_cpn_body" | grep -qE '::(c|f|m|i|it|d|dyn_m):|__[0-9a-f]{8}'; then
    echo "FAIL: internal export tag or canonical ID in diagnostic: $1"
    exit 1
  fi
}

# Step 1: Clean upstream `base::count` -> check must PASS.
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
let LOG : Array[Int] = []

pub struct Item {
  pub x : Int
}

impl Eq for Item {
  fn equal(self : Item, other : Item) -> Bool {
    LOG.push(self.x)
    self.x == other.x
  }
}

pub struct Box {
  pub v : Int
}

pub fn Box::touch() -> Int {
  LOG.push(1)
  LOG.length()
}

pub fn count() -> Int {
  1
}

pub fn pick(x~ : Int = LOG.length()) -> Int {
  x
}
EOF

cat > "$MID_DIR/src/lib.pion" <<'EOF'
import "base"
import "base" as b

pub use base::count as re_count

pub fn wrap_plain() -> Int {
  base::count()
}

pub fn wrap_alias() -> Int {
  b::count()
}

pub fn wrap_eq(a : base::Item, b2 : base::Item) -> Bool {
  a == b2
}

pub fn wrap_static() -> Int {
  b::Box::touch()
}

pub fn wrap_pick_explicit() -> Int {
  b::pick(x=7)
}

pub fn wrap_pick_default() -> Int {
  b::pick()
}
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "mid"

pub fn main(w : World) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = mid::wrap_plain()
      let _ = mid::wrap_alias()
      let _ = mid::re_count()
      let _ = mid::wrap_pick_explicit()
    })
  })
  0
}
EOF

PION_CACHE_DIR="$CAS_DIR" "$PIONC" check "$APP_DIR" >/dev/null

# Step 2: Edit ONLY `base::count` body to touch `LOG` (signature unchanged!).
# Same CAS must invalidate `mid` and `app` and report E_NOT_SEND, matching cold CAS.
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
let LOG : Array[Int] = []

pub struct Item {
  pub x : Int
}

impl Eq for Item {
  fn equal(self : Item, other : Item) -> Bool {
    LOG.push(self.x)
    self.x == other.x
  }
}

pub struct Box {
  pub v : Int
}

pub fn Box::touch() -> Int {
  LOG.push(1)
  LOG.length()
}

pub fn count() -> Int {
  LOG.push(1)
  LOG.length()
}

pub fn pick(x~ : Int = LOG.length()) -> Int {
  x
}
EOF

OUT_WARM_DIRTY=$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" check "$APP_DIR" 2>&1 || true)
echo "$OUT_WARM_DIRTY" | grep -q '"code":"E_NOT_SEND"' || {
  echo "FAIL: warm CAS did not invalidate when base::count added mut-global effect:"
  echo "$OUT_WARM_DIRTY"
  exit 1
}

OUT_COLD_DIRTY=$(PION_CACHE_DIR="$COLD_CAS_1" "$PIONC" check "$APP_DIR" 2>&1 || true)
echo "$OUT_COLD_DIRTY" | grep -q '"code":"E_NOT_SEND"' || {
  echo "FAIL: cold CAS did not reject tainted base::count:"
  echo "$OUT_COLD_DIRTY"
  exit 1
}

check_public_names "$OUT_WARM_DIRTY"
check_public_names "$OUT_COLD_DIRTY"

# Step 3: Edit ONLY `base::count` body back to pure `1`. Same CAS must pass again!
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
let LOG : Array[Int] = []

pub struct Item {
  pub x : Int
}

impl Eq for Item {
  fn equal(self : Item, other : Item) -> Bool {
    LOG.push(self.x)
    self.x == other.x
  }
}

pub struct Box {
  pub v : Int
}

pub fn Box::touch() -> Int {
  LOG.push(1)
  LOG.length()
}

pub fn count() -> Int {
  1
}

pub fn pick(x~ : Int = LOG.length()) -> Int {
  x
}
EOF

PION_CACHE_DIR="$CAS_DIR" "$PIONC" check "$APP_DIR" >/dev/null
PION_CACHE_DIR="$COLD_CAS_2" "$PIONC" check "$APP_DIR" >/dev/null

# Step 4: Verify cross-package custom Eq, static method, and omitted default param all reject in spawn.
check_reject() {
  LABEL="$1"
  BODY="$2"
  cat > "$APP_DIR/src/main.pion" <<EOF
import "base"
import "mid"

pub fn main(w : World) -> Int {
  let a = base::Item::{ x: 1 }
  let b = base::Item::{ x: 2 }
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      $BODY
    })
  })
  0
}
EOF
  OUT=$(PION_CACHE_DIR="$CAS_DIR" "$PIONC" check "$APP_DIR" 2>&1 || true)
  echo "$OUT" | grep -q '"code":"E_NOT_SEND"' || {
    echo "FAIL ($LABEL): expected E_NOT_SEND, got:"
    echo "$OUT"
    exit 1
  }
  check_public_names "$OUT"
}

check_reject "xpkg custom Eq wrapper" "let _ = mid::wrap_eq(a, b)"
check_reject "xpkg custom Eq direct" "let _ = a == b"
check_reject "xpkg static method wrapper" "let _ = mid::wrap_static()"
check_reject "xpkg static method direct" "let _ = base::Box::touch()"
check_reject "xpkg omitted default wrapper" "let _ = mid::wrap_pick_default()"
check_reject "xpkg omitted default direct" "let _ = base::pick()"

# Step 5: Shared-CAS parity across `query types`, `lint`, and `check`.
# Seeding a fresh CAS via `query types` or `lint` must produce byte-identical `.pionsig`
# markers and invalidate downstream `check` identically when `base::count` changes.
CAS_QT="$TMP_DIR/cas_qt"
CAS_LINT="$TMP_DIR/cas_lint"
CAS_CHK="$TMP_DIR/cas_chk"
mkdir -p "$CAS_QT" "$CAS_LINT" "$CAS_CHK"
cat > "$APP_DIR/src/main.pion" <<'EOF'
import "mid"

pub fn main(w : World) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = mid::wrap_plain()
    })
  })
  0
}
EOF
PION_CACHE_DIR="$CAS_CHK" "$PIONC" check "$APP_DIR" >/dev/null
PION_CACHE_DIR="$CAS_QT" "$PIONC" query types "$APP_DIR" >/dev/null
PION_CACHE_DIR="$CAS_LINT" "$PIONC" lint "$APP_DIR" >/dev/null
QT_COUNT=0
for sig_f in "$CAS_QT"/sig/*.pionsig; do
  [ -f "$sig_f" ] || continue
  QT_COUNT=$((QT_COUNT + 1))
  bn=$(basename "$sig_f")
  [ -f "$CAS_CHK/sig/$bn" ] || {
    echo "FAIL: check did not write matching .pionsig $bn from query types"
    exit 1
  }
  cmp -s "$sig_f" "$CAS_CHK/sig/$bn" || {
    echo "FAIL: .pionsig mismatch between query types and check for $bn"
    diff -u "$sig_f" "$CAS_CHK/sig/$bn" || true
    exit 1
  }
done
[ "$QT_COUNT" -ge 2 ] || {
  echo "FAIL: expected at least 2 dependency .pionsig files from query types, found $QT_COUNT"
  exit 1
}
LINT_COUNT=0
for sig_f in "$CAS_LINT"/sig/*.pionsig; do
  [ -f "$sig_f" ] || continue
  LINT_COUNT=$((LINT_COUNT + 1))
  bn=$(basename "$sig_f")
  [ -f "$CAS_CHK/sig/$bn" ] || {
    echo "FAIL: check did not write matching .pionsig $bn from lint"
    exit 1
  }
  cmp -s "$sig_f" "$CAS_CHK/sig/$bn" || {
    echo "FAIL: .pionsig mismatch between lint and check for $bn"
    diff -u "$sig_f" "$CAS_CHK/sig/$bn" || true
    exit 1
  }
done
[ "$LINT_COUNT" -ge 2 ] || {
  echo "FAIL: expected at least 2 dependency .pionsig files from lint, found $LINT_COUNT"
  exit 1
}

# Mutate `base::count` body to touch `LOG`: both `query types`-seeded and `lint`-seeded CAS must reject!
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
let LOG : Array[Int] = []

pub struct Item {
  pub x : Int
}

impl Eq for Item {
  fn equal(self : Item, other : Item) -> Bool {
    LOG.push(self.x)
    self.x == other.x
  }
}

pub struct Box {
  pub v : Int
}

pub fn Box::touch() -> Int {
  LOG.push(1)
  LOG.length()
}

pub fn count() -> Int {
  LOG.push(1)
  LOG.length()
}

pub fn pick(x~ : Int = LOG.length()) -> Int {
  x
}
EOF
OUT_QT=$(PION_CACHE_DIR="$CAS_QT" "$PIONC" check "$APP_DIR" 2>&1 || true)
echo "$OUT_QT" | grep -q '"code":"E_NOT_SEND"' || {
  echo "FAIL: query-types-seeded CAS missed mut-global invalidation:"
  echo "$OUT_QT"
  exit 1
}
OUT_LINT=$(PION_CACHE_DIR="$CAS_LINT" "$PIONC" check "$APP_DIR" 2>&1 || true)
echo "$OUT_LINT" | grep -q '"code":"E_NOT_SEND"' || {
  echo "FAIL: lint-seeded CAS missed mut-global invalidation:"
  echo "$OUT_LINT"
  exit 1
}

# Step 6: Real `pionc check` (record_pir_tys == false) end-to-end coverage for:
# - instance `#into` via `?` (`ParseErr::to_app` -> `f:converted` in `.pionsig`)
# - generic custom `impl[T] Eq` (`Holder[Item]` tainted vs `Holder[Int]` / `Keyed[Item]` clean)
# - `dyn Trait` dispatch (`dyn_m:Reader::read` propagated across packages)
CAS_R4="$TMP_DIR/cas_r4"
mkdir -p "$CAS_R4"
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
let LOG : Array[Int] = []

pub struct Item {
  pub x : Int
}

impl Eq for Item {
  fn equal(self : Item, other : Item) -> Bool {
    LOG.push(self.x)
    self.x == other.x
  }
}

pub struct ParseErr {
  pub code : Int
}

pub struct AppErr {
  pub code : Int
}

#into
pub fn ParseErr::to_app(self : ParseErr) -> AppErr {
  LOG.push(self.code)
  AppErr::{ code: self.code }
}

fn fail_parse() -> Result[Int, ParseErr] {
  Err(ParseErr::{ code: 1 })
}

pub fn converted() -> Result[Int, AppErr] {
  let n = fail_parse()?
  Ok(n)
}

pub struct Holder[T] {
  pub v : T
}

impl[T : Eq] Eq for Holder[T] {
  fn equal(self : Holder[T], other : Holder[T]) -> Bool {
    self.v == other.v
  }
}

pub struct Keyed[T] {
  pub k : Int
  pub v : T
}

impl[T] Eq for Keyed[T] {
  fn equal(self : Keyed[T], other : Keyed[T]) -> Bool {
    self.k == other.k
  }
}

pub trait Reader {
  fn read(self) -> Int
}

pub struct BadReader {
  pub id : Int
}

impl Reader for BadReader {
  fn read(self : BadReader) -> Int {
    LOG.push(self.id)
    LOG.length()
  }
}

pub fn run_dyn() -> Int {
  let r : dyn Reader = BadReader::{ id: 1 }
  r.read()
}
EOF

cat > "$MID_DIR/src/lib.pion" <<'EOF'
import "base"

pub fn call_converted() -> Int {
  match base::converted() {
    Ok(v) => v
    Err(_) => 0
  }
}

pub fn call_holder_bad(a : base::Holder[base::Item], b : base::Holder[base::Item]) -> Bool {
  a == b
}

pub fn call_holder_ok(a : base::Holder[Int], b : base::Holder[Int]) -> Bool {
  a == b
}

pub fn call_keyed_ok(a : base::Keyed[base::Item], b : base::Keyed[base::Item]) -> Bool {
  a == b
}

pub fn call_dyn_direct(r : dyn base::Reader) -> Int {
  r.read()
}

pub fn call_dyn_wrap() -> Int {
  base::run_dyn()
}
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base"
import "mid"

pub fn main(w : World) -> Int {
  let hi1 = base::Holder::{ v: 1 }
  let hi2 = base::Holder::{ v: 2 }
  let ki1 = base::Keyed::{ k: 1, v: base::Item::{ x: 1 } }
  let ki2 = base::Keyed::{ k: 1, v: base::Item::{ x: 2 } }
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = mid::call_holder_ok(hi1, hi2)
      let _ = mid::call_keyed_ok(ki1, ki2)
    })
  })
  0
}
EOF
PION_CACHE_DIR="$CAS_R4" "$PIONC" check "$APP_DIR" >/dev/null

# Verify `.pionsig` exported `f:converted` and `dyn_m:Reader::read` under real `pionc check`!
grep -q "f:converted" "$CAS_R4"/sig/*.pionsig || {
  echo "FAIL: real pionc check .pionsig missing f:converted (instance #into via ?)"
  exit 1
}
grep -q "dyn_m:Reader::read" "$CAS_R4"/sig/*.pionsig || {
  echo "FAIL: real pionc check .pionsig missing dyn_m:Reader::read"
  exit 1
}

check_r4_reject() {
  LABEL="$1"
  BODY="$2"
  cat > "$APP_DIR/src/main.pion" <<EOF
import "base"
import "mid"

pub fn main(w : World) -> Int {
  let hb1 = base::Holder::{ v: base::Item::{ x: 1 } }
  let hb2 = base::Holder::{ v: base::Item::{ x: 2 } }
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      $BODY
    })
  })
  0
}
EOF
  OUT=$(PION_CACHE_DIR="$CAS_R4" "$PIONC" check "$APP_DIR" 2>&1 || true)
  echo "$OUT" | grep -q '"code":"E_NOT_SEND"' || {
    echo "FAIL (R4 $LABEL): expected E_NOT_SEND, got:"
    echo "$OUT"
    exit 1
  }
}

check_r4_reject "instance #into via ?" "let _ = mid::call_converted()"
check_r4_reject "generic custom Eq Holder[Item]" "let _ = mid::call_holder_bad(hb1, hb2)"
check_r4_reject "dyn Trait via upstream wrap" "let _ = mid::call_dyn_wrap()"
check_r4_reject "dyn Trait direct xpkg" "let r : dyn base::Reader = base::BadReader::{ id: 2 }; let _ = mid::call_dyn_direct(r)"

# Check both renderers with a package alias, including the standalone package
# name after a dynamic method. Reuse the same dependency cache on the second run.
cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base" as b

#any_thread
pub extern "C" fn entry() -> Int {
  let r : dyn b::Reader = b::BadReader::{ id: 1 }
  r.read()
}

pub fn main(w : World) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let r : dyn b::Reader = b::BadReader::{ id: 2 }
      let _ = r.read()
    })
  })
  0
}
EOF
for mode in cold warm; do
  rc=0
  out=$(PION_CACHE_DIR="$TMP_DIR/cas_diag" "$PIONC" check --json "$APP_DIR") || rc=$?
  if [ "$rc" -eq 0 ] || ! echo "$out" | grep -qF 'cannot reach `dyn b::Reader::read` in `b`' ||
    ! echo "$out" | grep -qF 'cannot call `dyn b::Reader::read` across `spawn`'; then
    echo "FAIL ($mode): expected both dynamic method diagnostics with alias b: $out"
    exit 1
  fi
  check_public_names "$out"
done

# Step 7: Upstream `dyn Trait` library with ZERO mutable globals + downstream `impl` (both 2-hop & 3-hop)
# plus regular recursive `Chain[Array[Int]]` with `Mutex[T]` over `Channel`.
CAS_R5="$TMP_DIR/cas_r5"
mkdir -p "$CAS_R5"
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
pub trait Reader {
  fn read(self) -> Int
}

pub fn inspect(r : dyn Reader) -> Int {
  r.read()
}
EOF

cat > "$MID_DIR/src/lib.pion" <<'EOF'
import "base"

pub fn relay(r : dyn base::Reader) -> Int {
  base::inspect(r)
}
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base"
import "mid"

let LOG : Array[Int] = []

pub struct BadReader {
  pub id : Int
}

impl base::Reader for BadReader {
  fn read(self : BadReader) -> Int {
    LOG.push(self.id)
    LOG.length()
  }
}

pub fn through_library() -> Int {
  let r : dyn base::Reader = BadReader::{ id: 1 }
  base::inspect(r)
}

pub fn through_mid() -> Int {
  let r : dyn base::Reader = BadReader::{ id: 2 }
  mid::relay(r)
}

enum Chain[T] {
  Nil
  Node(Mutex[T], Chain[T])
}

pub fn main() -> Int {
  let ch : Channel[Chain[Array[Int]]] = Channel::new(1)
  let m : Mutex[Array[Int]] = Mutex::new([1, 2])
  let _ = ch.send(Chain::Node(m, Chain::Nil))
  through_library() + through_mid()
}
EOF
PION_CACHE_DIR="$CAS_R5" "$PIONC" check "$APP_DIR" >/dev/null
grep -q "dyn_dep:f:inspect->Reader::read" "$CAS_R5"/sig/*.pionsig || {
  echo "FAIL: upstream .pionsig missing dyn_dep:f:inspect->Reader::read"
  exit 1
}
grep -q "dyn_dep:f:relay->" "$CAS_R5"/sig/*.pionsig || {
  echo "FAIL: mid .pionsig missing transitive dyn_dep:f:relay->..."
  exit 1
}
grep -q "f:through_library" "$CAS_R5"/sig/*.pionsig || {
  echo "FAIL: downstream .pionsig missing f:through_library"
  exit 1
}
grep -q "f:through_mid" "$CAS_R5"/sig/*.pionsig || {
  echo "FAIL: downstream .pionsig missing f:through_mid"
  exit 1
}

for CALL in "through_library()" "through_mid()"; do
  cat > "$APP_DIR/src/main.pion" <<EOF
import "base"
import "mid"

let LOG : Array[Int] = []

pub struct BadReader {
  pub id : Int
}

impl base::Reader for BadReader {
  fn read(self : BadReader) -> Int {
    LOG.push(self.id)
    LOG.length()
  }
}

pub fn through_library() -> Int {
  let r : dyn base::Reader = BadReader::{ id: 1 }
  base::inspect(r)
}

pub fn through_mid() -> Int {
  let r : dyn base::Reader = BadReader::{ id: 2 }
  mid::relay(r)
}

pub fn main(w : World) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = $CALL
    })
  })
  0
}
EOF
  OUT=$(PION_CACHE_DIR="$CAS_R5" "$PIONC" check "$APP_DIR" 2>&1 || true)
  echo "$OUT" | grep -q '"code":"E_NOT_SEND"' || {
    echo "FAIL (R5 downstream impl via $CALL): expected E_NOT_SEND, got:"
    echo "$OUT"
    exit 1
  }
done

# Clean downstream impl (no mutable global): warm CAS must allow both `base::inspect` and `mid::relay` in `spawn`!
cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base"
import "mid"

pub struct GoodReader {
  pub id : Int
}

impl base::Reader for GoodReader {
  fn read(self : GoodReader) -> Int {
    self.id + 1
  }
}

pub fn main(w : World) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let r1 : dyn base::Reader = GoodReader::{ id: 1 }
      let _ = base::inspect(r1)
      let r2 : dyn base::Reader = GoodReader::{ id: 2 }
      let _ = mid::relay(r2)
    })
  })
  0
}
EOF
PION_CACHE_DIR="$CAS_R5" "$PIONC" check "$APP_DIR" >/dev/null

# Step 8: Same type implementing two traits with the same method name (`First::read` tainted vs
# `Second::read` pure) in BOTH declaration orders — `.pionsig` must be identical and only `first` tainted;
# plus finite 3-layer `BoxM` and 3-param rotating `Rot` over `Channel`.
CAS_R6A="$TMP_DIR/cas_r6a"
CAS_R6B="$TMP_DIR/cas_r6b"
mkdir -p "$CAS_R6A" "$CAS_R6B"
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
pub trait First {
  fn read(self) -> Int
}

pub trait Second {
  fn read(self) -> Int
}

pub fn inspect_first(r : dyn First) -> Int {
  r.read()
}

pub fn inspect_second(r : dyn Second) -> Int {
  r.read()
}

pub fn ignore_second[T : Second](_x : T) -> Int {
  7
}

pub fn call_generic_first[T : First](x : T) -> Int {
  x.read()
}

pub fn call_generic_second[T : Second](x : T) -> Int {
  x.read()
}

let BASE_LOG : Array[Int] = []

fn base_def_touch() -> Int {
  BASE_LOG.push(1)
  BASE_LOG.length()
}

pub struct Inspector {
  pub tag : Int
}

pub fn Inspector::measure[T : First](self : Inspector, x : T) -> Int {
  self.tag + x.read()
}

pub fn Inspector::choose[T : First](self : Inspector, x : T, n~ : Int = x.read()) -> Int {
  self.tag + n
}

pub fn Inspector::ordinary(self : Inspector, n~ : Int = base_def_touch()) -> Int {
  self.tag + n
}

pub fn mk_inspector() -> Inspector {
  Inspector::{ tag: 1 }
}

pub fn pick_first[T : First](x : T, n~ : Int = x.read()) -> Int {
  n
}

pub fn compare_def[T : Eq](x : T, y : T, yes~ : Bool = x == y) -> Bool {
  yes
}
EOF

cat > "$MID_DIR/src/lib.pion" <<'EOF'
import "base"

let MID_LOG : Array[Int] = []

impl base::First for Int {
  fn read(self : Int) -> Int {
    MID_LOG.push(self)
    MID_LOG.length()
  }
}

pub fn unused_mid() -> Int { 0 }
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base"
import "mid"

let LOG : Array[Int] = []

pub struct Dual {
  pub id : Int
}

impl base::First for Dual {
  fn read(self : Dual) -> Int {
    LOG.push(self.id)
    LOG.length()
  }
}

impl base::Second for Dual {
  fn read(self : Dual) -> Int {
    self.id + 1
  }
}

pub fn call_first() -> Int {
  let r : dyn base::First = Dual::{ id: 1 }
  base::inspect_first(r)
}

pub fn call_second() -> Int {
  let r : dyn base::Second = Dual::{ id: 1 }
  base::inspect_second(r)
}

pub fn constant_bound() -> Int {
  base::ignore_second(Dual::{ id: 1 })
}

pub fn pure_gen_second() -> Int {
  base::call_generic_second(Dual::{ id: 1 })
}

pub fn bad_gen_first() -> Int {
  base::call_generic_first(Dual::{ id: 1 })
}

pub fn bad_gen_builtin_int() -> Int {
  base::call_generic_first(2)
}

pub fn bad_gen_default_omit() -> Int {
  base::pick_first(Dual::{ id: 1 })
}

pub fn pure_gen_default_explicit() -> Int {
  base::pick_first(Dual::{ id: 1 }, n=9)
}

pub fn bad_dot_measure() -> Int {
  let v = base::mk_inspector()
  v.measure(Dual::{ id: 1 })
}

pub fn bad_static_measure() -> Int {
  base::Inspector::measure(base::mk_inspector(), Dual::{ id: 1 })
}

pub fn bad_dot_choose_omit() -> Int {
  let v = base::mk_inspector()
  v.choose(Dual::{ id: 1 })
}

pub fn pure_dot_choose_expl() -> Int {
  let v = base::mk_inspector()
  v.choose(Dual::{ id: 1 }, n=9)
}

pub fn bad_dot_ord_omit() -> Int {
  let v = base::mk_inspector()
  v.ordinary()
}

pub fn pure_dot_ord_expl() -> Int {
  let v = base::mk_inspector()
  v.ordinary(n=9)
}

fn touch_local_def() -> Int {
  LOG.push(9)
  LOG.length()
}

pub fn choose_shadow(n~ : Int = touch_local_def()) -> Int {
  n
}

pub fn from_local_cb(choose_shadow : () -> Int) -> Int {
  choose_shadow()
}

pub fn pure_shadow_cb() -> Int {
  from_local_cb(fn() -> Int { 7 })
}

pub struct EqItem {
  pub v : Int
}

impl Eq for EqItem {
  fn equal(self : EqItem, other : EqItem) -> Bool {
    LOG.push(self.v)
    self.v == other.v
  }
}

pub fn bad_eq_def_omit() -> Bool {
  base::compare_def(EqItem::{ v: 1 }, EqItem::{ v: 2 })
}

pub fn pure_eq_def_expl() -> Bool {
  base::compare_def(EqItem::{ v: 1 }, EqItem::{ v: 2 }, yes=true)
}

enum BoxM[T] {
  Wrap(Mutex[T])
}

enum Rot[A, B, C] {
  End
  Step(Mutex[A], Rot[B, C, A])
}

enum StabChain[T] {
  End
  Step(Mutex[T], StabChain[Array[Int]])
}

enum Stab3[A, B, C] {
  End
  Step(Mutex[A], Stab3[B, C, Array[Int]])
}

pub fn main(w : World) -> Int {
  let c1 : Channel[BoxM[BoxM[BoxM[Array[Int]]]]] = Channel::new(1)
  let _ = c1.send(BoxM::Wrap(Mutex::new(BoxM::Wrap(Mutex::new(BoxM::Wrap(Mutex::new([1])))))))
  let c2 : Channel[Rot[Array[Int], Array[Int], Int]] = Channel::new(1)
  let _ = c2.send(Rot::End)
  let c3 : Channel[StabChain[Int]] = Channel::new(1)
  let _ = c3.send(StabChain::End)
  let c4 : Channel[Stab3[Int, Int, Int]] = Channel::new(1)
  let _ = c4.send(Stab3::End)
  let _ = mid::unused_mid()
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = call_second() + constant_bound() + pure_gen_second() + pure_gen_default_explicit() + pure_dot_choose_expl() + pure_dot_ord_expl() + pure_shadow_cb()
      let _ = pure_eq_def_expl()
    })
  })
  0
}
EOF
PION_CACHE_DIR="$CAS_R6A" "$PIONC" check "$APP_DIR" >/dev/null
for BAD_FN in f:call_first f:bad_gen_first f:bad_gen_builtin_int f:bad_gen_default_omit f:bad_dot_measure f:bad_static_measure f:bad_dot_choose_omit f:bad_dot_ord_omit f:bad_eq_def_omit; do
  grep -q "^// @pion-mut-global ${BAD_FN}\$" "$CAS_R6A"/sig/*.pionsig || {
    echo "FAIL (R6 order1): .pionsig missing unconditional $BAD_FN"
    exit 1
  }
done
for CLEAN_FN in f:call_second f:constant_bound f:pure_gen_second f:pure_gen_default_explicit f:pure_dot_choose_expl f:pure_dot_ord_expl f:from_local_cb f:pure_shadow_cb f:pure_eq_def_expl; do
  if grep -q "^// @pion-mut-global ${CLEAN_FN}\$" "$CAS_R6A"/sig/*.pionsig; then
    echo "FAIL (R6 order1): .pionsig falsely tainted $CLEAN_FN"
    exit 1
  fi
done
grep -h '^// @pion-mut-global ' "$CAS_R6A"/sig/*.pionsig | sort > "$TMP_DIR/r6a_marks.txt"

# Swap impl order (`Second` first, `First` second): must produce identical marks!
cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base"
import "mid"

let LOG : Array[Int] = []

pub struct Dual {
  pub id : Int
}

impl base::Second for Dual {
  fn read(self : Dual) -> Int {
    self.id + 1
  }
}

impl base::First for Dual {
  fn read(self : Dual) -> Int {
    LOG.push(self.id)
    LOG.length()
  }
}

pub fn call_first() -> Int {
  let r : dyn base::First = Dual::{ id: 1 }
  base::inspect_first(r)
}

pub fn call_second() -> Int {
  let r : dyn base::Second = Dual::{ id: 1 }
  base::inspect_second(r)
}

pub fn constant_bound() -> Int {
  base::ignore_second(Dual::{ id: 1 })
}

pub fn pure_gen_second() -> Int {
  base::call_generic_second(Dual::{ id: 1 })
}

pub fn bad_gen_first() -> Int {
  base::call_generic_first(Dual::{ id: 1 })
}

pub fn bad_gen_builtin_int() -> Int {
  base::call_generic_first(2)
}

pub fn bad_gen_default_omit() -> Int {
  base::pick_first(Dual::{ id: 1 })
}

pub fn pure_gen_default_explicit() -> Int {
  base::pick_first(Dual::{ id: 1 }, n=9)
}

pub fn bad_dot_measure() -> Int {
  let v = base::mk_inspector()
  v.measure(Dual::{ id: 1 })
}

pub fn bad_static_measure() -> Int {
  base::Inspector::measure(base::mk_inspector(), Dual::{ id: 1 })
}

pub fn bad_dot_choose_omit() -> Int {
  let v = base::mk_inspector()
  v.choose(Dual::{ id: 1 })
}

pub fn pure_dot_choose_expl() -> Int {
  let v = base::mk_inspector()
  v.choose(Dual::{ id: 1 }, n=9)
}

pub fn bad_dot_ord_omit() -> Int {
  let v = base::mk_inspector()
  v.ordinary()
}

pub fn pure_dot_ord_expl() -> Int {
  let v = base::mk_inspector()
  v.ordinary(n=9)
}

fn touch_local_def() -> Int {
  LOG.push(9)
  LOG.length()
}

pub fn choose_shadow(n~ : Int = touch_local_def()) -> Int {
  n
}

pub fn from_local_cb(choose_shadow : () -> Int) -> Int {
  choose_shadow()
}

pub fn pure_shadow_cb() -> Int {
  from_local_cb(fn() -> Int { 7 })
}

pub struct EqItem {
  pub v : Int
}

impl Eq for EqItem {
  fn equal(self : EqItem, other : EqItem) -> Bool {
    LOG.push(self.v)
    self.v == other.v
  }
}

pub fn bad_eq_def_omit() -> Bool {
  base::compare_def(EqItem::{ v: 1 }, EqItem::{ v: 2 })
}

pub fn pure_eq_def_expl() -> Bool {
  base::compare_def(EqItem::{ v: 1 }, EqItem::{ v: 2 }, yes=true)
}

pub fn main(w : World) -> Int {
  let _ = mid::unused_mid()
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = call_second() + constant_bound() + pure_gen_second() + pure_gen_default_explicit() + pure_dot_choose_expl() + pure_dot_ord_expl() + pure_shadow_cb()
      let _ = pure_eq_def_expl()
    })
  })
  0
}
EOF
PION_CACHE_DIR="$CAS_R6B" "$PIONC" check "$APP_DIR" >/dev/null
for BAD_FN in f:call_first f:bad_gen_first f:bad_gen_builtin_int f:bad_gen_default_omit f:bad_dot_measure f:bad_static_measure f:bad_dot_choose_omit f:bad_dot_ord_omit f:bad_eq_def_omit; do
  grep -q "^// @pion-mut-global ${BAD_FN}\$" "$CAS_R6B"/sig/*.pionsig || {
    echo "FAIL (R6 order2): .pionsig missing unconditional $BAD_FN"
    exit 1
  }
done
for CLEAN_FN in f:call_second f:constant_bound f:pure_gen_second f:pure_gen_default_explicit f:pure_dot_choose_expl f:pure_dot_ord_expl f:from_local_cb f:pure_shadow_cb f:pure_eq_def_expl; do
  if grep -q "^// @pion-mut-global ${CLEAN_FN}\$" "$CAS_R6B"/sig/*.pionsig; then
    echo "FAIL (R6 order2): .pionsig falsely tainted $CLEAN_FN"
    exit 1
  fi
done
grep -h '^// @pion-mut-global ' "$CAS_R6B"/sig/*.pionsig | sort > "$TMP_DIR/r6b_marks.txt"
cmp -s "$TMP_DIR/r6a_marks.txt" "$TMP_DIR/r6b_marks.txt" || {
  echo "FAIL (R6): impl declaration order changed exported @pion-mut-global marks:"
  diff -u "$TMP_DIR/r6a_marks.txt" "$TMP_DIR/r6b_marks.txt" || true
  exit 1
}

# Verify spawn calling `call_first()` is rejected in order2 (`Second` declared before `First`)
cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base"

let LOG : Array[Int] = []

pub struct Dual {
  pub id : Int
}

impl base::Second for Dual {
  fn read(self : Dual) -> Int {
    self.id + 1
  }
}

impl base::First for Dual {
  fn read(self : Dual) -> Int {
    LOG.push(self.id)
    LOG.length()
  }
}

pub fn call_first() -> Int {
  let r : dyn base::First = Dual::{ id: 1 }
  base::inspect_first(r)
}

pub fn main(w : World) -> Int {
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = call_first()
    })
  })
  0
}
EOF
OUT_R6=$(PION_CACHE_DIR="$CAS_R6B" "$PIONC" check "$APP_DIR" 2>&1 || true)
echo "$OUT_R6" | grep -q '"code":"E_NOT_SEND"' || {
  echo "FAIL (R6 order2 spawn call_first): expected E_NOT_SEND, got:"
  echo "$OUT_R6"
  exit 1
}

# Step 9: Custom generic `impl Eq` with reordered type params (`impl[B : Eq, A] Eq for Pair[A, B]`),
# non-Eq trait obligation (`impl[T : Value] Eq for ByValue[T]`), and unused-T `Keyed[T]` forwarded via `same()`.
CAS_R11="$TMP_DIR/cas_r11"
mkdir -p "$CAS_R11"
cat > "$MID_DIR/src/lib.pion" <<'EOF'
pub fn unused_mid_r11() -> Int {
  0
}
EOF
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
pub trait Value {
  fn value(self) -> Int
}

impl Value for Int {
  fn value(self : Int) -> Int {
    self
  }
}

pub struct Pair[A, B] {
  pub first : A
  pub second : B
}

impl[B : Eq, A] Eq for Pair[A, B] {
  fn equal(self : Pair[A, B], other : Pair[A, B]) -> Bool {
    self.second == other.second
  }
}

pub struct ByValue[T] {
  pub v : T
}

impl[T : Value] Eq for ByValue[T] {
  fn equal(self : ByValue[T], other : ByValue[T]) -> Bool {
    self.v.value() == other.v.value()
  }
}

pub struct Keyed[T] {
  pub k : Int
  pub v : T
}

impl[T : Eq] Eq for Keyed[T] {
  fn equal(self : Keyed[T], other : Keyed[T]) -> Bool {
    self.k == other.k
  }
}

pub fn same[U : Eq](a : U, b : U) -> Bool {
  a == b
}

pub fn keys_relay[T : Eq](a : Keyed[T], b : Keyed[T]) -> Bool {
  same(a, b)
}

pub fn by_val_relay[T : Value](a : ByValue[T], b : ByValue[T]) -> Bool {
  same(a, b)
}

pub struct Boxed[A] {
  pub v : A
}

impl[A : Eq] Eq for Boxed[A] {
  fn equal(self : Boxed[A], other : Boxed[A]) -> Bool {
    self.v == other.v
  }
}

#derive(Eq)
pub struct Duo[A, B] {
  pub left : Boxed[A]
  pub right : ByValue[B]
}

pub fn duo_single[U : Value](x : Duo[Int, U], y : Duo[Int, U]) -> Bool {
  x == y
}

pub fn duo_nested[U : Value](x : Duo[Duo[Int, U], Int], y : Duo[Duo[Int, U], Int]) -> Bool {
  x == y
}
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base"

let LOG : Array[Int] = []

pub struct Item {
  pub v : Int
}

impl Eq for Item {
  fn equal(self : Item, other : Item) -> Bool {
    LOG.push(self.v)
    self.v == other.v
  }
}

impl base::Value for Item {
  fn value(self : Item) -> Int {
    LOG.push(self.v)
    self.v
  }
}

pub fn first_item(a : base::Pair[Item, Int], b : base::Pair[Item, Int]) -> Bool {
  a == b
}

pub fn second_item(a : base::Pair[Int, Item], b : base::Pair[Int, Item]) -> Bool {
  a == b
}

pub fn by_value(a : base::ByValue[Item], b : base::ByValue[Item]) -> Bool {
  a == b
}

pub fn by_value_same(a : base::ByValue[Item], b : base::ByValue[Item]) -> Bool {
  base::same(a, b)
}

pub fn by_value_relay(a : base::ByValue[Item], b : base::ByValue[Item]) -> Bool {
  base::by_val_relay(a, b)
}

pub fn duo_nested_call(x : base::Duo[base::Duo[Int, Item], Int], y : base::Duo[base::Duo[Int, Item], Int]) -> Bool {
  base::duo_nested(x, y)
}

pub fn keyed_relay(a : base::Keyed[Item], b : base::Keyed[Item]) -> Bool {
  base::keys_relay(a, b)
}

pub fn main(w : World) -> Int {
  let p1 = base::Pair::{ first: Item::{ v: 1 }, second: 10 }
  let p2 = base::Pair::{ first: Item::{ v: 2 }, second: 10 }
  let k1 = base::Keyed::{ k: 1, v: Item::{ v: 1 } }
  let k2 = base::Keyed::{ k: 1, v: Item::{ v: 2 } }
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = first_item(p1, p2)
      let _ = keyed_relay(k1, k2)
      let _ = base::keys_relay(k1, k2)
    })
  })
  0
}
EOF
PION_CACHE_DIR="$CAS_R11" "$PIONC" check "$APP_DIR" >/dev/null
for BAD_FN in f:second_item f:by_value f:by_value_same f:by_value_relay f:duo_nested_call; do
  grep -q "^// @pion-mut-global ${BAD_FN}\$" "$CAS_R11"/sig/*.pionsig || {
    echo "FAIL (R11): .pionsig missing $BAD_FN"
    exit 1
  }
done
for CLEAN_FN in f:first_item f:keyed_relay; do
  if grep -q "^// @pion-mut-global ${CLEAN_FN}\$" "$CAS_R11"/sig/*.pionsig; then
    echo "FAIL (R11): .pionsig falsely tainted $CLEAN_FN"
    exit 1
  fi
done
for REQ_DEP in "tp_dep:f:duo_single#0->Value::value" "tp_dep:f:duo_nested#0->Value::value"; do
  grep -q "^// @pion-mut-global ${REQ_DEP}\$" "$CAS_R11"/sig/*.pionsig || {
    echo "FAIL (R13): upstream .pionsig missing $REQ_DEP"
    exit 1
  }
done
for BAD_DEP in "tp_dep:f:keys_relay#0->@builtin:Eq::equal" "tp_dep:f:duo_single#0->@builtin:Eq::equal" "tp_dep:f:duo_nested#0->@builtin:Eq::equal"; do
  if grep -q "^// @pion-mut-global ${BAD_DEP}\$" "$CAS_R11"/sig/*.pionsig; then
    echo "FAIL (R13): upstream .pionsig falsely exported $BAD_DEP"
    exit 1
  fi
done

# ---------------------------------------------------------------------------
# #any_thread extern "C" fn cross-package cold/warm CAS & dependency body change
# (no `spawn` in app; unmarked extern "C" fn remains accepted unchanged)
# ---------------------------------------------------------------------------
AT_WARM_CAS="$TMP_DIR/cas_any_thread_warm"
AT_COLD_CAS="$TMP_DIR/cas_any_thread_cold"
mkdir -p "$AT_WARM_CAS" "$AT_COLD_CAS"

cat > "$BASE_DIR/src/lib.pion" <<'EOF'
let LOG : Array[Int] = []

pub fn count() -> Int {
  1
}

pub fn dirty() -> Int {
  LOG.push(1)
  LOG.length()
}
EOF

cat > "$MID_DIR/src/lib.pion" <<'EOF'
import "base"

pub fn relay() -> Int {
  base::count()
}
EOF

cat > "$APP_DIR/src/main.pion" <<'EOF'
import "base"
import "mid"

#any_thread
pub extern "C" fn cb_entry() -> Int {
  mid::relay()
}

pub extern "C" fn legacy_unmarked() -> Int {
  base::dirty()
}
EOF

# 1. Cold clean -> PASS (unmarked legacy_unmarked calling base::dirty() stays allowed).
AT_OK1=$(PION_CACHE_DIR="$AT_WARM_CAS" "$PIONC" check --json "$APP_DIR")
echo "$AT_OK1" | grep -q '"ok":true' || {
  echo "FAIL (any_thread step 1): expected clean pass, got: $AT_OK1"
  exit 1
}

# 2. Mutate upstream base::count() body to touch LOG -> warm CAS AND fresh cold CAS must FAIL with E_NOT_SEND.
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
let LOG : Array[Int] = []

pub fn count() -> Int {
  LOG.push(1)
  LOG.length()
}

pub fn dirty() -> Int {
  LOG.push(1)
  LOG.length()
}
EOF

for AT_MODE in warm cold; do
  if [ "$AT_MODE" = "warm" ]; then
    AT_CAS="$AT_WARM_CAS"
  else
    AT_CAS="$AT_COLD_CAS"
  fi
  AT_RC=0
  AT_OUT=$(PION_CACHE_DIR="$AT_CAS" "$PIONC" check --json "$APP_DIR") || AT_RC=$?
  if [ "$AT_RC" -eq 0 ] || ! echo "$AT_OUT" | grep -q '"code":"E_NOT_SEND"' || ! echo "$AT_OUT" | grep -q 'cb_entry'; then
    echo "FAIL (any_thread step 2 $AT_MODE): expected E_NOT_SEND on cb_entry (rc=$AT_RC): $AT_OUT"
    exit 1
  fi
  AT_BODY=$(printf '%s' "$AT_OUT" | strip_json_files)
  if printf '%s\n' "$AT_BODY" | grep -qE '(^|[^A-Za-z0-9_])(c:|f:|m:|i:|it:|d:|dyn_m:|ext:)'; then
    echo "FAIL (any_thread step 2 $AT_MODE): diagnostic leaked internal key: $AT_OUT"
    exit 1
  fi
done

# 3. Revert base::count() to clean -> warm CAS must PASS again.
cat > "$BASE_DIR/src/lib.pion" <<'EOF'
let LOG : Array[Int] = []

pub fn count() -> Int {
  1
}

pub fn dirty() -> Int {
  LOG.push(1)
  LOG.length()
}
EOF

AT_OK3=$(PION_CACHE_DIR="$AT_WARM_CAS" "$PIONC" check --json "$APP_DIR")
echo "$AT_OK3" | grep -q '"ok":true' || {
  echo "FAIL (any_thread step 3 warm): expected pass after revert, got: $AT_OK3"
  exit 1
}

# 4. Multi-file non-manifest incremental `pionc build`: unchanged `#any_thread`
# entry file + unchanged relay file, edit only sibling helper file to touch `!Send`.
AT_MF_DIR="$TMP_DIR/any_thread_multifile"
AT_MF_WARM_CAS="$TMP_DIR/cas_at_mf_warm"
AT_MF_COLD_CAS="$TMP_DIR/cas_at_mf_cold"
mkdir -p "$AT_MF_DIR" "$AT_MF_WARM_CAS" "$AT_MF_COLD_CAS"

cat > "$AT_MF_DIR/a_entry.pion" <<'EOF'
#any_thread
pub extern "C" fn mf_entry() -> Int {
  mid_helper()
}
EOF

cat > "$AT_MF_DIR/b_mid.pion" <<'EOF'
fn mid_helper() -> Int {
  leaf_helper()
}
EOF

cat > "$AT_MF_DIR/c_leaf.pion" <<'EOF'
let MF_LOG : Array[Int] = []

fn leaf_helper() -> Int {
  1
}

pub fn main() -> Int {
  unsafe { mf_entry() }
}
EOF

PION_CACHE_DIR="$AT_MF_WARM_CAS" "$PIONC" build -o "$TMP_DIR/at_mf_bin" "$AT_MF_DIR" >/dev/null

# Edit ONLY c_leaf.pion so leaf_helper() now touches MF_LOG; a_entry.pion and b_mid.pion stay untouched.
cat > "$AT_MF_DIR/c_leaf.pion" <<'EOF'
let MF_LOG : Array[Int] = []

fn leaf_helper() -> Int {
  MF_LOG.push(1)
  MF_LOG.length()
}

pub fn main() -> Int {
  unsafe { mf_entry() }
}
EOF

for AT_MF_MODE in warm cold; do
  if [ "$AT_MF_MODE" = "warm" ]; then
    AT_MF_CAS="$AT_MF_WARM_CAS"
  else
    AT_MF_CAS="$AT_MF_COLD_CAS"
  fi
  AT_MF_RC=0
  AT_MF_OUT=$(PION_CACHE_DIR="$AT_MF_CAS" "$PIONC" build -o "$TMP_DIR/at_mf_bin_$AT_MF_MODE" "$AT_MF_DIR" 2>&1) || AT_MF_RC=$?
  if [ "$AT_MF_RC" -eq 0 ] || ! echo "$AT_MF_OUT" | grep -q 'E_NOT_SEND' || ! echo "$AT_MF_OUT" | grep -q 'mf_entry'; then
    echo "FAIL (any_thread multifile $AT_MF_MODE): expected E_NOT_SEND on mf_entry (rc=$AT_MF_RC): $AT_MF_OUT"
    exit 1
  fi
done

# Revert c_leaf.pion -> warm incremental build must pass again.
cat > "$AT_MF_DIR/c_leaf.pion" <<'EOF'
let MF_LOG : Array[Int] = []

fn leaf_helper() -> Int {
  1
}

pub fn main() -> Int {
  unsafe { mf_entry() }
}
EOF

PION_CACHE_DIR="$AT_MF_WARM_CAS" "$PIONC" build -o "$TMP_DIR/at_mf_bin_ok" "$AT_MF_DIR" >/dev/null

echo "[PASS] mut_global_workspace (canonical IDs, as/pub-use/static, warm CAS add/remove + query/lint parity, xpkg Eq/defaults/#into/generic-Eq/bidirectional-dyn-Trait/dual-impl-order/Chain+BoxM+Rot/reordered-Eq+ByValue+Keyed, #any_thread cold/warm + multifile-incremental)"
