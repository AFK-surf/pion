#!/bin/sh
# `Mutex[MutableStruct]`, `m.unlock(v)` and `m.update(f)` under real OS threads
# (dev, --release, ASan, TSan) and on Wasm32, plus `pionc lint`'s
# `L_MUTEX_LOCK_UNBALANCED`.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
export PION_CACHE_DIR="$CAS_DIR/dev"

cat > "$TMP_DIR/mx.pion" <<'EOF'
struct Inner {
  mut name : String
  mut tags : Array[String]
}

struct Stats {
  mut hits : Int64
  mut last : String
  mut inner : Inner
  log : Array[String]
  by_key : Map[String, Int]
}

fn bump(mut n : Int64, mut s : String, id : Int) -> Unit {
  n = n + 1L
  s = "m" + id.to_string()
}

pub fn main(world : World) -> Int {
  let st = Stats::{ hits: 0L, last: "", inner: Inner::{ name: "", tags: [] }, log: [], by_key: Map::new() }
  let m : Mutex[Stats] = Mutex::new(st)
  let rows : Mutex[Array[Inner]] = Mutex::new([])
  let count : Mutex[Int] = Mutex::new(0)
  let text : Mutex[String] = Mutex::new("")
  let raced : Mutex[String] = Mutex::new("mx_init_payload")
  let raced_reads = AtomicInt::new(0)
  let workers = 6
  let iters = 1500
  scope(world, fn(s : Scope) -> Unit {
    let mut w = 0
    while w < workers {
      let id = w
      spawn(s, fn() -> Unit {
        let mut i = 0
        while i < iters {
          let key = "k" + (i % 7).to_string()
          // Standalone unlocked `m.set(...)` racing with zero-RC `with_lock` readers
          // and in-lock `m.set(...)` (regression for unlocked set UAF/double-free).
          if id % 3 == 0 {
            raced.set("mx_set_" + id.to_string() + "_" + i.to_string())
          } else if id % 3 == 1 {
            let n = raced.with_lock(fn(rs : String) -> Int { rs.length() })
            if n >= 7 {
              let _ = raced_reads.fetch_add(1)
            }
          } else {
            let cur = raced.lock()
            if cur.length() >= 7 {
              raced.set("mx_lk_" + id.to_string() + "_" + i.to_string())
              let _ = raced_reads.fetch_add(1)
            }
            raced.unlock()
          }
          // Field writes of a frozen struct: scalars, Strings, nested structs, containers.
          m.with_lock(fn(v : Stats) -> Unit {
            v.hits = v.hits + 1L
            v.last = "w" + id.to_string() + ":" + i.to_string()
            v.inner.name = v.last + "!"
            if i % 50 == 0 {
              v.log.push(v.last)
              v.inner.tags.push(key)
              v.inner = Inner::{ name: v.inner.name, tags: v.inner.tags.copy() }
            }
            v.by_key.set(key, v.by_key.get(key).unwrap_or(0) + 1)
          })
          // `mut` write-back into fields inside `update` (store + release in one step).
          m.update(fn(g0 : Stats) -> Stats {
            let mut g = g0
            bump(mut g.hits, mut g.last, id)
            g
          })
          rows.with_lock(fn(rs : Array[Inner]) -> Unit {
            if rs.length() < 32 {
              rs.push(Inner::{ name: key, tags: [] })
            } else {
              rs[i % 32].name = key + "x"
              rs[i % 32].tags.push(key)
              if rs[i % 32].tags.length() > 8 {
                rs[i % 32].tags = []
              }
            }
          })
          count.update(fn(c : Int) -> Int { c + 1 })
          if i % 100 == 0 {
            text.update(fn(t : String) -> String { t + "." })
            let c = count.lock()
            count.unlock(c + 1000)
          }
          i = i + 1
        }
      })
      w = w + 1
    }
  })
  let hits = m.with_lock(fn(v : Stats) -> Int64 { v.hits })
  let nlog = m.with_lock(fn(v : Stats) -> Int { v.log.length() })
  let ntags = m.with_lock(fn(v : Stats) -> Int { v.inner.tags.length() })
  let total = m.with_lock(fn(v : Stats) -> Int {
    let mut t = 0
    for k in v.by_key.keys() {
      t = t + v.by_key.get(k).unwrap_or(0)
    }
    t
  })
  let last_ok = m.with_lock(fn(v : Stats) -> Bool { v.last.starts_with("m") && v.inner.name.ends_with("!") })
  let nrows = rows.with_lock(fn(rs : Array[Inner]) -> Int { rs.length() })
  let c = count.with_lock(fn(x : Int) -> Int { x })
  let tl = text.with_lock(fn(t : String) -> Int { t.length() })
  let rr = raced_reads.load()
  io_println(
    world,
    "MX hits=" + hits.to_string() + " log=" + nlog.to_string() + " tags=" + ntags.to_string() + " total=" +
    total.to_string() + " last_ok=" + last_ok.to_string() + " rows=" + nrows.to_string() + " count=" +
    c.to_string() + " text=" + tl.to_string() + " raced=" + rr.to_string(),
  )
  0
}
EOF
EXPECT="MX hits=18000 log=180 tags=180 total=9000 last_ok=true rows=32 count=99000 text=90 raced=6000"

check_out() {
  if [ "$2" != "$EXPECT" ]; then
    echo "FAIL: mutex_struct_update $1 output mismatch: $2" >&2
    exit 1
  fi
  echo "mutex_struct_update $1 -> $2"
}

check_out dev "$("$PIONC" run "$TMP_DIR/mx.pion")"
PION_CACHE_DIR="$CAS_DIR/rel" "$PIONC" build --release -o "$TMP_DIR/mx_rel" "$TMP_DIR/mx.pion"
check_out release "$("$TMP_DIR/mx_rel")"
if command -v node >/dev/null 2>&1; then
  check_out wasm32 "$(PION_CACHE_DIR="$CAS_DIR/wasm" "$PIONC" run --target wasm32 "$TMP_DIR/mx.pion")"
else
  echo "NOTE: node unavailable; skipping wasm32 run"
fi

CC_BIN="${CC:-cc}"
for KIND in address thread; do
  if CC="$CC_BIN" sh "$ROOT_DIR/scripts/san-rt.sh" "$KIND" "$TMP_DIR/libpionrt_$KIND.a"; then
    printf '#!/bin/sh\nexec "%s" -fsanitize=%s "$@"\n' "$CC_BIN" "$KIND" > "$TMP_DIR/cc_$KIND.sh"
    chmod +x "$TMP_DIR/cc_$KIND.sh"
    CC="$TMP_DIR/cc_$KIND.sh" PION_RT_LIB="$TMP_DIR/libpionrt_$KIND.a" PION_CACHE_DIR="$CAS_DIR/$KIND" \
      "$PIONC" build --release -o "$TMP_DIR/mx_$KIND" "$TMP_DIR/mx.pion"
    check_out "$KIND" "$("$TMP_DIR/mx_$KIND")"
  else
    echo "NOTE: cc -fsanitize=$KIND unavailable; skipping"
  fi
done

# Unowned `m.unlock()` and `m.unlock(v)` must trap fail-closed on native and Wasm32.
for CASE in unlock_bare unlock_val; do
  if [ "$CASE" = "unlock_bare" ]; then
    CALL="m.unlock()"
  else
    CALL="m.unlock(99)"
  fi
  cat > "$TMP_DIR/$CASE.pion" <<EOF
pub fn main() -> Int {
  let m : Mutex[Int] = Mutex::new(1)
  $CALL
  0
}
EOF
  PION_CACHE_DIR="$CAS_DIR/trap" "$PIONC" build --release -o "$TMP_DIR/${CASE}_bin" "$TMP_DIR/$CASE.pion"
  TRC=0
  "$TMP_DIR/${CASE}_bin" >/dev/null 2>&1 || TRC=$?
  [ "$TRC" -ne 0 ] || { echo "FAIL: native $CASE must trap on unowned unlock" >&2; exit 1; }
  if command -v node >/dev/null 2>&1; then
    WRC=0
    PION_CACHE_DIR="$CAS_DIR/trap_w" "$PIONC" run --target wasm32 "$TMP_DIR/$CASE.pion" >/dev/null 2>&1 || WRC=$?
    [ "$WRC" -ne 0 ] || { echo "FAIL: wasm32 $CASE must trap on unowned unlock" >&2; exit 1; }
  fi
done

# `pionc lint`: an early return while locked is reported; the balanced form is clean.
cat > "$TMP_DIR/lint_bad.pion" <<'EOF'
pub fn first(m : Mutex[Int]) -> Int {
  let v = m.lock()
  if v == 0 {
    return 0
  }
  m.unlock()
  v
}
EOF
cat > "$TMP_DIR/lint_ok.pion" <<'EOF'
pub fn first(m : Mutex[Int]) -> Int {
  let v = m.lock()
  let x = if v == 0 { 0 } else { v + 1 }
  m.unlock(x)
  x
}
EOF
RC=0
BAD="$("$PIONC" lint --json "$TMP_DIR/lint_bad.pion")" || RC=$?
[ "$RC" -eq 1 ] || { echo "FAIL: lint_bad expected rc=1, got $RC: $BAD" >&2; exit 1; }
printf '%s' "$BAD" | grep -q '"line":4,"col":5,"code":"L_MUTEX_LOCK_UNBALANCED"' ||
  { echo "FAIL: lint_bad missing L_MUTEX_LOCK_UNBALANCED at 4:5: $BAD" >&2; exit 1; }
OK="$("$PIONC" lint --json "$TMP_DIR/lint_ok.pion")" || { echo "FAIL: lint_ok not clean: $OK" >&2; exit 1; }

# Cross-package private-field Send struct + cold/warm CAS check for bare Mutex::lock()
XP_DIR="$TMP_DIR/xp_ws"
mkdir -p "$XP_DIR/packages/model/src" "$XP_DIR/packages/app/src"
cat > "$XP_DIR/pion.toml" <<'EOF'
[workspace]
members = ["packages/model", "packages/app"]
EOF
cat > "$XP_DIR/packages/model/pion.toml" <<'EOF'
[package]
name = "model"
EOF
cat > "$XP_DIR/packages/model/src/lib.pion" <<'EOF'
struct PrivInner { n : Int }
struct PrivBad { mut xs : Array[Int] }
pub struct WrapOk { inner : PrivInner }
pub struct WrapBad { inner : PrivBad }
pub fn mk_ok() -> WrapOk { WrapOk::{ inner: PrivInner::{ n: 42 } } }
pub fn mk_bad() -> WrapBad { WrapBad::{ inner: PrivBad::{ xs: [] } } }
pub fn p1() -> Int { 1 }
pub fn p2() -> Int { 2 }
pub fn p3() -> Int { 3 }
pub fn p4() -> Int { 4 }
EOF
cat > "$XP_DIR/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
[dependencies]
model = { path = "../model" }
EOF
cat > "$XP_DIR/packages/app/src/main.pion" <<'EOF'
import "model"
pub fn main() -> Int {
  let m : Mutex[model::WrapOk] = Mutex::new(model::mk_ok())
  let _ = m.lock()
  m.unlock()
  0
}
EOF
PION_CACHE_DIR="$CAS_DIR/xp" "$PIONC" check "$XP_DIR/packages/app" >/dev/null
PION_CACHE_DIR="$CAS_DIR/xp" "$PIONC" check "$XP_DIR/packages/app" >/dev/null
cat > "$XP_DIR/packages/app/src/main.pion" <<'EOF'
import "model"
pub fn main() -> Int {
  let m : Mutex[model::WrapBad] = Mutex::new(model::mk_bad())
  let _ = m.lock()
  m.unlock()
  0
}
EOF
XP_BAD_RC=0
XP_BAD_OUT="$(PION_CACHE_DIR="$CAS_DIR/xp" "$PIONC" check "$XP_DIR/packages/app" 2>&1)" || XP_BAD_RC=$?
[ "$XP_BAD_RC" -ne 0 ] && printf '%s' "$XP_BAD_OUT" | grep -q '"code":"E_NOT_SEND"' ||
  { echo "FAIL: xpkg WrapBad bare lock() expected E_NOT_SEND, got rc=$XP_BAD_RC: $XP_BAD_OUT" >&2; exit 1; }

echo "[PASS] mutex_struct_update (dev + release + wasm32 + ASan + TSan + lint + xpkg-lock)"
