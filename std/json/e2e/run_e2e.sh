#!/bin/sh
set -eu

# `#derive(Json)` / `#derive(Show)` and the std/json streaming API end to end:
#  1. encode output byte-identical to Rust serde_json (every case but the
#     floats, whose output is pinned and whose corpus must round-trip) and Go
#     encoding/json (the cases listed in oracle/go.enc.txt), decode error table
#     and `Show` output against expected files, native and Wasm32;
#  2. derived types across packages (library -> two dependents -> app) on the
#     `.pionstub` path and the dependency-source path: one copy of non-generic
#     derived code, callers written as `v.write_json(sb)` / `T::read_json(r)`
#     keep working when generic impls replace the generic inherent methods;
#  3. the entry points that reuse or print source: check --json (diagnostic
#     positions), check --server (repeated overlays), lint / lint --fix, fmt,
#     query defs / analyze, extract-lean.
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
E2E="$ROOT_DIR/std/json/e2e"
W=$(mktemp -d)
trap 'chmod -R u+w "$W" 2>/dev/null || true; rm -rf "$W"' EXIT
export PION_CACHE_DIR="$W/cas"

fail() {
  echo "FAIL: std/json e2e: $*" >&2
  exit 1
}
expect() {
  printf '%s' "$1" | grep -q -- "$2" || fail "$3: expected '$2' in: $1"
}
expect_not() {
  if printf '%s' "$1" | grep -q -- "$2"; then fail "$3: unexpected '$2' in: $1"; fi
}
# Runs a built program; Windows consoles end lines with CRLF.
out_of() {
  "$@" | tr -d '\r'
}
# Compares ignoring CR (Windows checkouts may turn the expected files into CRLF).
same() {
  tr -d '\r' < "$1" > "$W/same_a"
  tr -d '\r' < "$2" > "$W/same_b"
  if ! cmp -s "$W/same_a" "$W/same_b"; then
    diff "$W/same_a" "$W/same_b" >&2 || true
    fail "$3"
  fi
}

# --- 1) fixture vs serde_json / Go / expected files -------------------------
APP="$W/derive_app.exe"
"$PIONC" build -o "$APP" "$E2E/app" || fail "build fixture"
"$APP" enc > "$W/enc.txt"
# Everything but the `f_*` (float) cases: byte-identical to serde_json. Floats
# are written as `Double::to_string` (+ `.0`), which differs from ryu in a few
# layouts (see oracle/README.md): Pion's own output is pinned instead, and the
# float corpus below checks round-trips and the rate of serde-identical text.
grep -v '^f_' "$E2E/oracle/serde.enc.txt" > "$W/serde.nofloat.txt"
tr -d '\r' < "$W/enc.txt" | grep -v '^f_' > "$W/enc.nofloat.txt"
same "$W/serde.nofloat.txt" "$W/enc.nofloat.txt" "encode output differs from serde_json"
tr -d '\r' < "$W/enc.txt" | grep '^f_' > "$W/enc.float.txt"
same "$E2E/expected.enc.floats.txt" "$W/enc.float.txt" "float encode output differs from expected.enc.floats.txt"
# Go: only the ids of go.enc.txt (integral / exponent floats, enums, tuples
# and chars are laid out differently by encoding/json, see oracle/README.md).
tr -d '\r' < "$E2E/oracle/go.enc.txt" > "$W/go.enc.txt"
tr -d '\r' < "$W/enc.txt" > "$W/enc.lf.txt"
while IFS="$(printf '\t')" read -r id want; do
  got=$(grep "^$id	" "$W/enc.lf.txt" | cut -f2-)
  [ "$got" = "$want" ] || fail "Go parity $id: got '$got' want '$want'"
done < "$W/go.enc.txt"
"$APP" dec > "$W/dec.txt"
same "$E2E/expected.dec.txt" "$W/dec.txt" "decode table differs"
[ "$(out_of "$APP" keys)" = "keys ok" ] || fail "derived key escaping differs from write_json_string: $(out_of "$APP" keys)"
# Structured float corpus (every normal power of two, the doubles around each
# power of ten, range boundaries, seeded random bits): every value round-trips
# and every serde text parses back exactly (hard); the share of normal values
# written byte-for-byte as serde_json is reported and must not drop below
# 7,663 / 7,785; one value of each kind of difference is pinned.
OUT=$(out_of "$APP" floats "$E2E/oracle/serde.floats.txt")
SUMMARY=$(printf '%s\n' "$OUT" | grep '^floats ' || true)
echo "json e2e: $SUMMARY"
expect "$SUMMARY" '^floats ok 7883 round-trip; normal identical to serde [0-9]* / 7785$' "float corpus: $SUMMARY"
SAME=$(printf '%s\n' "$SUMMARY" | sed 's/.*serde \([0-9]*\) .*/\1/')
[ "$SAME" -ge 7663 ] || fail "normal floats identical to serde_json dropped to $SAME / 7785"
# power of two: one digit more than the shortest
expect "$OUT" '^differs 0060000000000000 pion 7.1202363472230444e-307 serde 7.120236347223045e-307$' "float difference (power of two)"
# exponent padded to two digits
expect "$OUT" '^differs 3e20000000000000 pion 1.862645149230957e-09 serde 1.862645149230957e-9$' "float difference (exponent padding)"
# decimal / exponent switch points
expect "$OUT" '^differs 3ef0000000000000 pion 1.52587890625e-05 serde 0.0000152587890625$' "float difference (switch to exponent, small values)"
expect "$OUT" '^differs 430c6bf526340000 pion 1e+15 serde 1000000000000000.0$' "float difference (switch to exponent, large values)"
expect "$OUT" '^differs 4350000000000000 pion 18014398509481984.0 serde 1.8014398509481984e+16$' "float difference (17 significant digits stay decimal)"
"$APP" show > "$W/show.txt"
same "$E2E/expected.show.txt" "$W/show.txt" "Show output differs"

if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$W/derive_app.wasm" "$E2E/app" || fail "build wasm32"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/derive_app.wasm" enc > "$W/wenc.txt"
  same "$W/enc.txt" "$W/wenc.txt" "wasm32 encode differs from native"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/derive_app.wasm" dec > "$W/wdec.txt"
  same "$E2E/expected.dec.txt" "$W/wdec.txt" "wasm32 decode differs"
  FLOATS="$E2E/oracle/serde.floats.txt"
  if command -v cygpath >/dev/null 2>&1; then FLOATS=$(cygpath -m "$FLOATS"); fi
  WOUT=$(out_of node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/derive_app.wasm" floats "$FLOATS")
  [ "$WOUT" = "$OUT" ] || fail "wasm32 float corpus differs from native: $(printf '%s\n' "$WOUT" | grep '^floats' || true)"
else
  echo "NOTE: std/json e2e: node not found; skipping the Wasm32 derive run"
fi

# --- 2) across packages -------------------------------------------------------
write_toml() {
  name="$1"
  shift
  mkdir -p "$W/xp/$name"
  {
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\njson = { std = true }\nfmt = { std = true }\n' "$name"
    for d in "$@"; do printf '%s = { path = "../%s" }\n' "$d" "$d"; done
  } > "$W/xp/$name/pion.toml"
}
write_toml lib
cat > "$W/xp/lib/lib.pion" <<'EOF'
import "json"
import "fmt"

#derive(Json, Show)
pub struct Rec {
  #json(rename = "rec-id")
  pub id : Int
  pub tags : Array[String]
  #json(default = 5)
  pub n : Int
}

#derive(Json, Show)
pub struct Box[T] {
  pub v : T
  #json(rename = "all")
  pub vs : Array[Option[T]]
}

pub fn f1() -> Int { 1 }
pub fn f2() -> Int { 2 }
pub fn f3() -> Int { 3 }
pub fn f4() -> Int { 4 }
pub fn f5() -> Int { 5 }
EOF
for p in b c; do
  write_toml "$p" lib
  cat > "$W/xp/$p/$p.pion" <<EOF
import "lib"
import "json"

#derive(Json)
pub struct W$p {
  pub r : lib::Rec
  pub b : lib::Box[lib::Rec]
}

pub fn make_$p() -> String {
  let r = lib::Rec::{ id: 1, tags: ["$p"], n: 2 }
  json::to_string(W$p::{ r: r, b: lib::Box::{ v: r, vs: [None, Some(r)] } })
}
EOF
done
write_toml app lib b c
mkdir -p "$W/xp/app/src"
cat > "$W/xp/app/src/main.pion" <<'EOF'
import "lib"
import "b"
import "c"
import "json"
import "fmt"

/// Only the call forms that stay valid when generic derived types get trait
/// impls (generic impls for user traits): method calls and `Type::read_json`.
fn roundtrip_box(text : String) -> String {
  let r = json::reader(text)
  let v : Result[lib::Box[lib::Rec], json::DecodeError] = lib::Box::read_json(r)
  match v {
    Ok(bx) => {
      let sb = StringBuilder()
      bx.write_json(sb)
      sb.write_char(' ')
      bx.show(sb)
      sb.to_string()
    }
    Err(e) => e.to_string()
  }
}

pub fn main(world : World) -> Int {
  io_println(world, b::make_b())
  io_println(world, c::make_c())
  let r : Result[lib::Rec, json::DecodeError] = json::from_str("{\"rec-id\":9,\"tags\":[]}")
  match r {
    Ok(v) => io_println(world, fmt::show(v))
    Err(e) => io_println(world, e.to_string())
  }
  io_println(world, roundtrip_box("{\"v\":{\"rec-id\":1,\"tags\":[\"t\"],\"n\":3},\"all\":[null]}"))
  0
}
EOF
XP_WANT='{"r":{"rec-id":1,"tags":["b"],"n":2},"b":{"v":{"rec-id":1,"tags":["b"],"n":2},"all":[null,{"rec-id":1,"tags":["b"],"n":2}]}}
{"r":{"rec-id":1,"tags":["c"],"n":2},"b":{"v":{"rec-id":1,"tags":["c"],"n":2},"all":[null,{"rec-id":1,"tags":["c"],"n":2}]}}
Rec { id: 9, tags: [], n: 5 }
{"v":{"rec-id":1,"tags":["t"],"n":3},"all":[null]} Box { v: Rec { id: 1, tags: ["t"], n: 3 }, vs: [None] }'
"$PIONC" build -o "$W/xp_app.exe" "$W/xp/app" || fail "cross-package build"
[ "$(out_of "$W/xp_app.exe")" = "$XP_WANT" ] || fail "cross-package output: $(out_of "$W/xp_app.exe")"
if command -v nm >/dev/null 2>&1; then
  # Non-generic derived impls of `lib::Rec` exist once in the program.
  n=$(nm "$W/xp_app.exe" | grep -c 'WriteJson_N3_Rec_M11_write_ujson' || true)
  [ "$n" = "1" ] || fail "lib::Rec write_json symbols: $n (want 1)"
  n=$(nm "$W/xp_app.exe" | grep -c 'FromJson_N3_Rec_M10_read_ujson' || true)
  [ "$n" = "1" ] || fail "lib::Rec read_json symbols: $n (want 1)"
else
  echo "NOTE: std/json e2e: nm not found; skipping the single-copy symbol check"
fi
STUB=$(grep -l 'struct Rec' "$PION_CACHE_DIR"/sig/*.pionstub 2>/dev/null | head -1 || true)
[ -n "$STUB" ] || fail "lib has no .pionstub (expected the stub path)"
expect "$(cat "$STUB")" '#derive(Json, Show)' "stub keeps the derive"
expect "$(cat "$STUB")" '#json(rename = "rec-id")' "stub keeps #json attributes"
expect "$(cat "$STUB")" '#json(default = 5)' "stub keeps #json default"
# Rebuild after touching only `b`: `lib` comes from its `.pionstub`.
printf '\n// touched\n' >> "$W/xp/b/b.pion"
"$PIONC" build -o "$W/xp_app2.exe" "$W/xp/app" || fail "cross-package rebuild"
[ "$(out_of "$W/xp_app2.exe")" = "$XP_WANT" ] || fail "cross-package output after rebuild"
# Changing a #json attribute of `lib` changes what dependents print.
sed 's/rename = "rec-id"/rename = "rid"/' "$W/xp/lib/lib.pion" > "$W/xp/lib/lib.pion.new"
mv "$W/xp/lib/lib.pion.new" "$W/xp/lib/lib.pion"
"$PIONC" build -o "$W/xp_app3.exe" "$W/xp/app" || fail "rebuild after #json change"
expect "$(out_of "$W/xp_app3.exe")" '"rid":1' "dependents see the new key"
# A small library (no stub: dependents read its source).
write_toml tiny
cat > "$W/xp/tiny/tiny.pion" <<'EOF'
import "json"

#derive(Json)
pub enum Kind {
  On
  Off(Int)
}
EOF
write_toml tapp tiny
mkdir -p "$W/xp/tapp/src"
cat > "$W/xp/tapp/src/main.pion" <<'EOF'
import "tiny"
import "json"

pub fn main(world : World) -> Int {
  io_println(world, json::to_string(tiny::Kind::Off(3)) + json::to_string(tiny::Kind::On))
  0
}
EOF
"$PIONC" build -o "$W/tapp.exe" "$W/xp/tapp" || fail "small library build"
[ "$(out_of "$W/tapp.exe")" = '{"Off":3}"On"' ] || fail "small library output: $(out_of "$W/tapp.exe")"

# --- 3) entry points ---------------------------------------------------------
P="$W/p"
mkdir -p "$P/src"
printf '[package]\nname = "p"\nversion = "0.1.0"\n\n[dependencies]\njson = { std = true }\nfmt = { std = true }\n' > "$P/pion.toml"
cat > "$P/src/main.pion" <<'EOF'
import "json"
import "fmt"

#derive(Json, Show)
pub struct Conf {
  #json(rename = "listen-addr")
  addr : String
  #json(default = default_port())
  port : Int
}

fn default_port() -> Int {
  8080
}

#verify
pub fn twice(x : Int) -> Int {
  x * 2
}

pub fn main(world : World) -> Int {
  let c : Result[Conf, json::DecodeError] = json::from_str("{\"listen-addr\":\"h\"}")
  match c {
    Ok(v) => io_println(world, fmt::show(v))
    Err(e) => io_println(world, e.to_string())
  }
  0
}
EOF
OUT=$("$PIONC" check --json "$P")
expect "$OUT" '"ok":true' "check clean"
OUT=$("$PIONC" lint --json "$P")
expect "$OUT" '"ok":true' "lint: a provider import used only by #derive is used"
"$PIONC" fmt --check "$P" || fail "fmt --check on #derive / #json"
OUT=$("$PIONC" query defs --json "$P")
expect "$OUT" 'struct Conf { addr: String; port: Int } #derive(Json, Show) addr=#json(rename = \\"listen-addr\\") port=#json(default = default_port())' "query defs signature"
expect_not "$OUT" 'd__' "query defs hides generated helpers"
OUT=$("$PIONC" query analyze --json "$P")
expect_not "$OUT" 'd__' "query analyze hides generated helpers"
expect_not "$OUT" '"col":10737' "query analyze has no synthesized columns"
"$PIONC" extract-lean --out "$W/lean" --json "$P" > "$W/lean.json" || fail "extract-lean"
expect "$(cat "$W/lean.json")" '"ok":true' "extract-lean ok"
if grep -rq 'write_json\|read_json\|d__' "$W/lean"; then fail "extract-lean emitted derived code"; fi

# lint --fix removes a really unused import and keeps the provider import.
printf 'os = { std = true }\n' >> "$P/pion.toml"
awk '{ print } /^import "fmt"$/ { print "import \"os\"" }' "$P/src/main.pion" > "$P/src/main.pion.new"
mv "$P/src/main.pion.new" "$P/src/main.pion"
expect "$(cat "$P/src/main.pion")" 'import "os"' "unused import inserted"
"$PIONC" lint --fix --json "$P" > /dev/null || true
expect_not "$(cat "$P/src/main.pion")" 'import "os"' "lint --fix removed the unused import"
expect "$(cat "$P/src/main.pion")" 'import "json"' "lint --fix kept the provider import"
OUT=$("$PIONC" check --json "$P")
expect "$OUT" '"ok":true' "check after lint --fix"

# Diagnostics land on the user's source.
BAD="$W/bad"
mkdir -p "$BAD/src"
cp "$P/pion.toml" "$BAD/pion.toml"
cat > "$BAD/src/main.pion" <<'EOF'
import "json"

struct NoImpl {
  x : Int
}

#derive(Json)
struct A {
  n : NoImpl
  #json(default = "a(b, c)")
  m : Int
}

#derive(Json)
struct G[T] {
  v : T
}

pub fn main(world : World) -> Int {
  io_println(world, json::to_string(G::{ v: 1 }))
  0
}
EOF
OUT=$("$PIONC" check --json "$BAD" || true)
expect "$OUT" '"line":9,"col":3,"code":"E_TYPE_MISMATCH","message":"in code generated by `#derive`: unknown method `write_json` on type `NoImpl`' "missing impl reported on the field"
expect "$OUT" 'add `#derive(Json)` to its declaration' "missing impl fix-it"
expect "$OUT" '"line":10,"col":19,"code":"E_TYPE_MISMATCH","message":"`#json(default = ...)` value does not have the field'"'"'s type"' "default mismatch on the expression"
expect "$OUT" 'generic `#derive(Json)` type, which has no trait impl yet: use `v.to_json_string()`' "generic misuse hint"
expect_not "$OUT" '"col":10737' "no synthesized column reaches --json"
expect_not "$OUT" 'd__' "no generated name reaches --json"

# A derived method called from `#verify` code: the fix-it says it cannot be annotated.
VER="$W/ver"
mkdir -p "$VER/src"
cp "$BAD/pion.toml" "$VER/pion.toml"
cat > "$VER/src/main.pion" <<'EOF'
import "json"

#derive(Json)
pub struct V {
  a : Int
}

#verify
pub fn enc(v : V, sb : StringBuilder) -> Unit {
  v.write_json(sb)
}
EOF
OUT=$("$PIONC" check --json "$VER" || true)
expect "$OUT" 'E_VERIFY_UNVERIFIED_CALLEE' "#verify calling a derived method"
expect "$OUT" 'is generated by `#derive` and is never `#verify`' "derive-aware #verify fix-it"

# check --server: the same overlay twice, then the fixed file (expansion is idempotent).
python3 - "$P/src/main.pion" > "$W/srv.in" <<'EOF'
import json, sys
sys.stdout.reconfigure(newline="\n")  # one request per LF-terminated line on every OS
good = open(sys.argv[1], newline="").read()
bad = good.replace("port : Int", "port : Float")
for r in [{"id": 1, "files": {"src/main.pion": bad}}, {"id": 2, "files": {"src/main.pion": bad}},
          {"id": 3, "files": {"src/main.pion": good}}, {"id": 4, "files": {}}, {"id": 5, "quit": True}]:
    print(json.dumps(r))
EOF
OUT=$("$PIONC" check --server "$P" < "$W/srv.in")
[ "$(printf '%s\n' "$OUT" | grep -c 'E_DERIVE_UNSUPPORTED')" = "2" ] || fail "check --server overlays: $OUT"
expect "$(printf '%s\n' "$OUT" | sed -n 3p)" '"id":3,"ok":true' "check --server fixed overlay"
expect "$(printf '%s\n' "$OUT" | sed -n 4p)" '"id":4,"ok":true' "check --server baseline"
expect_not "$OUT" 'E_DUP_DEF' "check --server never duplicates derived impls"

# --- 3b) table-driven type shapes x attributes (shapes/gen.py) ---------------
if command -v python3 >/dev/null 2>&1; then
  python3 "$E2E/shapes/gen.py" "$W/shp" || fail "shapes/gen.py"
  "$PIONC" build -o "$W/shapes.exe" "$W/shp/shapes" || fail "build the type-shape matrix"
  OUT=$(out_of "$W/shapes.exe")
  expect "$OUT" '^ok [0-9]' "type-shape matrix round trip: $OUT"
  tr -d '\r' < "$W/shp/attrs.tsv" > "$W/shp/attrs.lf.tsv"
  while IFS="$(printf '\t')" read -r c want; do
    OUT=$("$PIONC" check --json "$W/shp/attrs/$c" 2>&1 || true)
    if [ "$want" = "ok" ]; then
      expect "$OUT" '"ok":true' "attribute case $c"
    else
      expect "$OUT" "\"code\":\"$want\"" "attribute case $c"
    fi
  done < "$W/shp/attrs.lf.tsv"
else
  echo "NOTE: std/json e2e: python3 not found; skipping the type-shape / attribute matrix"
fi

# --- 4) code size budget (std/json/e2e/size/check_size.py) --------------------
if command -v python3 >/dev/null 2>&1; then
  python3 "$E2E/size/check_size.py" "$PIONC" || fail "std/json code size budget"
else
  echo "NOTE: std/json e2e: python3 not found; skipping the code size budget"
fi

echo "std/json e2e: ok"
