#!/bin/sh
# `move v : T` parameters: the callee's `Mutex::new(move v)` / `m.set(move v)` freezes the
# caller's object in place and every object is released (dev, --release, Wasm32, ASan, TSan);
# `move` crosses packages through the `.pionstub` and the interface hash.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR" "$TMP_DIR/ws/lib/src" "$TMP_DIR/ws/app/src"
WS="$TMP_DIR/ws"

cat > "$WS/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
cat > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
EOF
cat > "$WS/lib/src/lib.pion" <<'EOF'
pub struct Page {
  pub mut hits : Int
  pub words : Map[String, Array[Int]]
}

pub trait Sink {
  put(self : Self, move v : Page) -> Unit
}

pub fn guard_it(move v : Page) -> Mutex[Page] { Mutex::new(move v) }

pub fn commit(m : Mutex[Page], move v : Page) -> Unit { m.set(move v) }

pub fn wrap[T](move v : T) -> Mutex[T] { Mutex::new(move v) }

pub fn relay[T](move v : T) -> Mutex[T] { wrap(move v) }

pub fn twice(world : World, move f : () -> Unit) -> Unit {
  scope(world, fn(s : Scope) -> Unit {
    spawn(s, f)
    spawn(s, f)
  })
}
EOF
cat > "$WS/app/src/main.pion" <<'EOF'
import "lib"

struct Cell { m : Mutex[lib::Page] }

impl lib::Sink for Cell {
  fn put(self : Cell, move v : lib::Page) -> Unit { self.m.set(move v) }
}

fn fill[S : lib::Sink](s : S, n : Int) -> Unit { s.put(page(n)) }

fn page(n : Int) -> lib::Page {
  let words : Map[String, Array[Int]] = Map::new()
  let mut i = 0
  while i < n {
    words.set("k" + i.to_string(), [i, i + 1])
    i = i + 1
  }
  lib::Page::{ hits: 0, words: words }
}

fn size(m : Mutex[lib::Page]) -> Int { m.with_lock(fn(p : lib::Page) -> Int { p.words.length() }) }

pub fn main(world : World) -> Int {
  let first = page(3)
  let m = lib::guard_it(move first)
  let gen = lib::relay([1, 2, 3])
  let texts = lib::wrap(["a" + size(m).to_string()])
  let cell = Cell::{ m: lib::guard_it(page(1)) }
  let spins = AtomicInt::new(0)
  let sum = AtomicInt::new(0)
  scope(world, fn(s : Scope) -> Unit {
    for w in 0..4 {
      spawn(s, fn() -> Unit {
        for i in 0..400 {
          if (i + w) % 8 == 0 {
            // A page built here is frozen by the callee and read by the other threads.
            let next = page(1 + i % 5)
            lib::commit(m, move next)
            fill(cell, 2)
          }
          m.with_lock(fn(p : lib::Page) -> Unit {
            p.hits = p.hits + 1
            p.words.set("w" + w.to_string(), [i])
          })
          gen.with_lock(fn(a : Array[Int]) -> Unit { if a.length() < 64 { a.push(i) } })
          texts.with_lock(fn(a : Array[String]) -> Unit { a[0] = "t" + i.to_string() })
          let _ = sum.fetch_add(m.with_lock(fn(p : lib::Page) -> Int { if p.words.length() > 0 { 1 } else { 0 } }))
        }
      })
    }
  })
  lib::twice(world, fn() -> Unit { let _ = spins.fetch_add(1) })
  io_println(
    world,
    "MOVE sum=" + sum.load().to_string() + " gen=" + gen.with_lock(fn(a : Array[Int]) -> Int { a.length() }).to_string() +
    " text=" + texts.with_lock(fn(a : Array[String]) -> Bool { a[0].starts_with("t") }).to_string() +
    " cell=" + size(cell.m).to_string() + " spins=" + spins.load().to_string(),
  )
  0
}
EOF
EXPECT="MOVE sum=1600 gen=64 text=true cell=2 spins=2"
check_out() {
  [ "$2" = "$EXPECT" ] || { echo "FAIL: move_param $1: $2 (want $EXPECT)" >&2; exit 1; }
  echo "move_param $1 -> $2"
}

check_out dev "$(PION_STRICT_STUB=1 PION_CACHE_DIR="$CAS_DIR/dev" "$PIONC" run "$WS/app")"
PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" build --release -o "$TMP_DIR/mv_rel" "$WS/app"
check_out release "$("$TMP_DIR/mv_rel")"
if command -v node >/dev/null 2>&1; then
  check_out wasm32 "$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 "$WS/app")"
fi
CC_BIN="${CC:-cc}"
for KIND in address thread; do
  if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$KIND" "$TMP_DIR/libpionrt_$KIND.a"; then
    printf '#!/bin/sh\nexec "%s" -fsanitize=%s "$@"\n' "$CC_BIN" "$KIND" > "$TMP_DIR/cc_$KIND.sh"
    chmod +x "$TMP_DIR/cc_$KIND.sh"
    CC="$TMP_DIR/cc_$KIND.sh" PION_RT_LIB="$TMP_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/$KIND" \
      "$PIONC" build --release -o "$TMP_DIR/mv_$KIND" "$WS/app"
    check_out "$KIND" "$("$TMP_DIR/mv_$KIND")"
  else
    echo "NOTE: cc -fsanitize=$KIND unavailable; skipping"
  fi
done

# Cross-package obligation, on one warm cache: the caller below never writes `move`.
export PION_STRICT_STUB=1 PION_CACHE_DIR="$CAS_DIR/xp"
cat > "$WS/lib/src/lib.pion" <<'EOF'
pub fn total(move v : Array[Int]) -> Int { v.length() }
pub fn wrap[T](move v : T) -> Mutex[T] { Mutex::new(move v) }
EOF
app() {
  printf 'import "lib"\n\n%s\n\npub fn main(world : World) -> Int {\n%s\n  let _ = world\n  0\n}\n' "$1" "$2" > "$WS/app/src/main.pion"
}
want() {
  RC=0
  OUT=$("$PIONC" check --json "$WS/app" 2>&1) || RC=$?
  case "$2" in
    ok) [ "$RC" -eq 0 ] || { echo "FAIL: $1 must check: $OUT" >&2; exit 1; } ;;
    *) { [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q "\"code\":\"$2\""; } || { echo "FAIL: $1 must report $2 (rc=$RC): $OUT" >&2; exit 1; } ;;
  esac
}
TLS='#thread_local
let tls : Array[Int] = [1]
fn get_tls() -> Array[Int] { tls }'
app '' '  let _ = lib::total([1])
  let _ = lib::wrap([2])'
want "fresh argument across packages" ok
app "$TLS" '  let _ = lib::total(get_tls())'
want "thread-local argument across packages" E_NOT_SEND
app "$TLS" '  let _ = lib::wrap(get_tls())'
want "thread-local argument of a generic across packages" E_NOT_SEND
app '' '  let a = [1]
  let _ = lib::wrap(a)
  a.push(2)'
want "aliased argument of a generic across packages" E_NOT_SEND
app '' '  let a = [1]
  let _ = lib::total(a)
  a.push(2)'
want "aliased argument across packages" E_NOT_SEND
# Dropping `move` changes the interface hash, so the unchanged importer is checked again; so does adding it.
sed 's/total(move v/total(v/' "$WS/lib/src/lib.pion" > "$TMP_DIR/lib_plain.pion"
cp "$WS/lib/src/lib.pion" "$TMP_DIR/lib_move.pion"
cp "$TMP_DIR/lib_plain.pion" "$WS/lib/src/lib.pion"
want "importer after \`move\` was dropped" ok
cp "$TMP_DIR/lib_move.pion" "$WS/lib/src/lib.pion"
want "importer after \`move\` came back" E_NOT_SEND

echo "[PASS] move_param (dev + release + wasm32 + ASan + TSan + cross-package stub and interface hash)"
