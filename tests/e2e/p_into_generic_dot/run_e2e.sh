#!/bin/sh
set -eu

# `#into` ergonomics E2E: generic `into` targets and leading-dot variants through one hop.
# Covers, across packages (A defines `Live[T]` + converters, B declares `into` APIs, C calls;
# D depends on B only and reaches A's types and converters transitively):
#   1. `fn View::measured[K : Eq](self, into key : Live[K], probe : K)` and a free generic fn fed
#      `String`, `Int` and `ReadSignal[String]` (Tier 1 `of_signal` beats Tier 2 `of_value`), plus
#      the optional named form `into k? : Live[K]`; the recorded conversion targets are concrete.
#   2. `v.align(.Center)`, `width(.Px(12.5))`, `width(.Auto)`, `opt(.Some(.End))`, `opt(.None)`
#      reaching `Align` / `Len` / `Option[Align]` through `Live::of_value`, while `.Is(..)` /
#      `.By(..)` keep meaning `Live`'s own variants.
# Run on the default PIR backend, the legacy QBE backend (`PION_PIR=0`) and Wasm32 (Node.js) with
# identical output, plus `pionc fmt --check`.

PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"

PROJ="$TMP_DIR/proj"
mkdir -p "$PROJ/pkg_a/src" "$PROJ/pkg_b/src" "$PROJ/pkg_c/src" "$PROJ/pkg_d/src"

cat > "$PROJ/pkg_a/pion.toml" <<'EOF'
[package]
name = "pkg_a"
version = "0.1.0"
EOF

cat > "$PROJ/pkg_a/src/lib.pion" <<'EOF'
pub struct ReadSignal[T] {
  pub v : T
}

pub fn ReadSignal::get[T](self : ReadSignal[T]) -> T {
  self.v
}

pub enum Align {
  Start
  Center
  End
}

pub enum Len {
  Px(Double)
  Auto
}

pub enum Live[T] {
  Is(T)
  By(() -> T)
}

#into
pub fn Live::of_value[T](v : T) -> Live[T] {
  Live::Is(v)
}

#into
pub fn Live::of_signal[T](s : ReadSignal[T]) -> Live[T] {
  Live::By(fn() -> T { s.get() })
}

pub fn Live::read[T](self : Live[T]) -> T {
  match self {
    .Is(v) => v
    .By(f) => f()
  }
}
EOF

cat > "$PROJ/pkg_b/pion.toml" <<'EOF'
[package]
name = "pkg_b"
version = "0.1.0"

[dependencies]
pkg_a = { path = "../pkg_a" }
EOF

cat > "$PROJ/pkg_b/src/lib.pion" <<'EOF'
import "pkg_a" as a

pub struct View {
  pub id : Int
}

pub fn View::measured[K : Eq](self : View, into key : a::Live[K], probe : K) -> Bool {
  self.id > 0 && key.read() == probe
}

pub fn View::align(self : View, into al : a::Live[a::Align]) -> Int {
  let _ = self
  match al.read() {
    .Start => 0
    .Center => 1
    .End => 2
  }
}

pub fn keyed[K : Eq](into key : a::Live[K], probe : K) -> Bool {
  key.read() == probe
}

pub fn opt_key[K : Eq](into k? : a::Live[K], probe~ : K) -> String {
  match k {
    .Some(l) => if l.read() == probe { "hit" } else { "miss" }
    .None => "none"
  }
}

pub fn width(into l : a::Live[a::Len]) -> Double {
  match l.read() {
    .Px(x) => x
    .Auto => -1.0
  }
}

pub fn opt(into l : a::Live[Option[a::Align]]) -> Int {
  match l.read() {
    Some(.End) => 2
    Some(_) => 1
    None => 0
  }
}
EOF

cat > "$PROJ/pkg_c/pion.toml" <<'EOF'
[package]
name = "pkg_c"
version = "0.1.0"

[dependencies]
pkg_a = { path = "../pkg_a" }
pkg_b = { path = "../pkg_b" }
EOF

cat > "$PROJ/pkg_c/src/main.pion" <<'EOF'
import "pkg_a" as a
import "pkg_b" as b

pub fn main(world : World) -> Int {
  let v = b::View::{ id: 1 }
  let s = a::ReadSignal::{ v: "sig" }
  let n = a::ReadSignal::{ v: 7 }
  let g1 = v.measured("abc", "abc")
  let g2 = v.measured(s, "sig")
  let g3 = v.measured(n, 8)
  let g4 = b::keyed(42, 42)
  let g5 = b::keyed(s, "nope")
  let o1 = b::opt_key(k="x", probe="x")
  let o2 = b::opt_key(k=n, probe=6)
  let o3 = b::opt_key(probe=1)
  let d1 = v.align(.Center)
  let d2 = v.align(.Is(.End))
  let d3 = v.align(.By(fn() { .Start }))
  let w1 = b::width(.Px(12.5))
  let w2 = b::width(.Auto)
  let p1 = b::opt(.Some(.End))
  let p2 = b::opt(.None)
  io_println(
    "g=\{g1},\{g2},\{g3},\{g4},\{g5} o=\{o1},\{o2},\{o3} d=\{d1},\{d2},\{d3} w=\{w1},\{w2} p=\{p1},\{p2}",
  )
  let _ = world
  0
}
EOF

# pkg_d depends on pkg_b only: `Live` / `Align` and their converters are reached transitively.
cat > "$PROJ/pkg_d/pion.toml" <<'EOF'
[package]
name = "pkg_d"
version = "0.1.0"

[dependencies]
pkg_b = { path = "../pkg_b" }
EOF

cat > "$PROJ/pkg_d/src/main.pion" <<'EOF'
import "pkg_b" as b

pub fn main(world : World) -> Int {
  let v = b::View::{ id: 3 }
  let g = v.measured("t", "t") && b::keyed(5, 5)
  let d = v.align(.End)
  let w = b::width(.Px(2.5))
  io_println("transitive g=\{g} d=\{d} w=\{w}")
  let _ = world
  0
}
EOF

FMT_JSON=$("$PIONC" fmt --check --json "$PROJ/pkg_a" "$PROJ/pkg_b" "$PROJ/pkg_c" "$PROJ/pkg_d")
if [ "$FMT_JSON" != '{"ok":true,"unformatted":[]}' ]; then
  echo "FAIL: p_into_generic_dot fmt --check failed: $FMT_JSON" >&2
  exit 1
fi

EXPECTED='g=true,true,false,true,false o=hit,miss,none d=1,2,0 w=12.5,-1 p=2,0'

NATIVE_OUT=$("$PIONC" run "$PROJ/pkg_c")
echo "p_into_generic_dot native -> $NATIVE_OUT"
if [ "$NATIVE_OUT" != "$EXPECTED" ]; then
  echo "FAIL: p_into_generic_dot native mismatch! expected='$EXPECTED' got='$NATIVE_OUT'" >&2
  exit 1
fi

LEGACY_OUT=$(PION_PIR=0 "$PIONC" run "$PROJ/pkg_c")
echo "p_into_generic_dot native PION_PIR=0 -> $LEGACY_OUT"
if [ "$LEGACY_OUT" != "$EXPECTED" ]; then
  echo "FAIL: p_into_generic_dot PION_PIR=0 mismatch! expected='$EXPECTED' got='$LEGACY_OUT'" >&2
  exit 1
fi

EXPECTED_D='transitive g=true d=2 w=2.5'
for MODE in 1 0; do
  D_OUT=$(PION_PIR=$MODE "$PIONC" run "$PROJ/pkg_d")
  echo "p_into_generic_dot transitive PION_PIR=$MODE -> $D_OUT"
  if [ "$D_OUT" != "$EXPECTED_D" ]; then
    echo "FAIL: p_into_generic_dot transitive mismatch (PION_PIR=$MODE)! expected='$EXPECTED_D' got='$D_OUT'" >&2
    exit 1
  fi
done

if command -v node >/dev/null 2>&1; then
  WASM_OUT=$(PION_WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$PIONC" run --target wasm32 "$PROJ/pkg_c")
  echo "p_into_generic_dot wasm32 -> $WASM_OUT"
  if [ "$WASM_OUT" != "$EXPECTED" ]; then
    echo "FAIL: p_into_generic_dot wasm32 mismatch! expected='$EXPECTED' got='$WASM_OUT'" >&2
    exit 1
  fi
else
  echo "NOTE: node not found; skipping p_into_generic_dot wasm32 run"
fi

echo "[PASS] p_into_generic_dot (generic into targets + leading-dot through #into; PIR + legacy QBE + Wasm32 + 3-pkg)"
