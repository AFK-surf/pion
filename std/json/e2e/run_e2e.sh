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
# `#derive(FromTree)` (tree/) runs in 1 and 2: its values, what it shares with
# the last value and random changes, native and Wasm32, and across packages.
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
. "$ROOT_DIR/tests/e2e/lib.sh"
W=$(mktemp -d)
SIZE_PID=""
# The background size check (step 4) writes into $W: wait for it first.
trap 'if [ -n "$SIZE_PID" ]; then wait "$SIZE_PID" 2>/dev/null || true; fi; chmod -R u+w "$W" 2>/dev/null || true; rm -rf "$W"' EXIT
export PION_CACHE_DIR="$W/cas"
e2e_seed_ccver "$W/cas"
e2e_seed_ccver "$W/cas_strict"

fail() {
  echo "FAIL: std/json e2e: $*" >&2
  exit 1
}
# Every external command costs a fork plus an exec under MSYS2 (two Windows
# processes, tens of ms each on a loaded runner): this script once started
# ~700 processes on Windows (86 s there, 3 s on Linux). The helpers below run
# in the shell itself wherever that gives the same answer.
#
# has_pat <text> <BRE>: `printf '%s' text | grep -q -- BRE`. A pattern without
# BRE metacharacters (. [ ] * ^ $ \) matches a line exactly when it is a
# substring of it, and no pattern here spans lines, so a substring test of the
# whole text gives grep's answer without a process; other patterns use grep.
has_pat() {
  case $2 in
    *"."* | *"["* | *"]"* | *"*"* | *"^"* | *"$"* | *"\\"*) printf '%s' "$1" | grep -q -- "$2" ;;
    *) case $1 in *"$2"*) return 0 ;; *) return 1 ;; esac ;;
  esac
}
expect() {
  has_pat "$1" "$2" || fail "$3: expected '$2' in: $1"
}
expect_not() {
  if has_pat "$1" "$2"; then fail "$3: unexpected '$2' in: $1"; fi
}
# Drop every JSON `"file"` field (including nested `edits[].file`) so random
# temp directory names never collide with negative assertions. Non-JSON lines
# pass through with any non-empty path_prefix arguments replaced by `<PATH>`.
strip_json_files() {
  python3 -S -c '
import json, os, sys

def strip(v):
    if isinstance(v, dict):
        return {k: strip(x) for k, x in v.items() if k != "file"}
    if isinstance(v, list):
        return [strip(x) for x in v]
    return v

def emit_json(obj):
    sys.stdout.buffer.write((json.dumps(strip(obj), ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8"))

prefixes = []
for p in sys.argv[1:]:
    if len(p) <= 1:
        continue
    if p not in prefixes:
        prefixes.append(p)
    rp = os.path.realpath(p)
    if len(rp) > 1 and rp not in prefixes:
        prefixes.append(rp)
prefixes.sort(key=len, reverse=True)

raw = sys.stdin.buffer.read().decode("utf-8", "replace")
s = raw.strip()
if s.startswith(("{", "[")):
    try:
        emit_json(json.loads(s))
        sys.exit(0)
    except ValueError:
        pass
for line in raw.splitlines(True):
    ls = line.strip()
    if ls.startswith(("{", "[")):
        try:
            emit_json(json.loads(ls))
            continue
        except ValueError:
            pass
    for p in prefixes:
        line = line.replace(p, "<PATH>")
    sys.stdout.buffer.write(line.encode("utf-8"))
' "$@"
}
CR=$(printf '\r')
# Runs a built program; Windows consoles end lines with CRLF. Same text as
# `"$@" | tr -d '\r'` inside `$(...)`, whose exit status is ignored too.
out_of() {
  _out=$("$@") || :
  while :; do
    case $_out in
      *"$CR"*) _out=${_out%%"$CR"*}${_out#*"$CR"} ;;
      *) break ;;
    esac
  done
  printf '%s\n' "$_out"
}
# Compares ignoring CR (Windows checkouts may turn the expected files into CRLF).
same() {
  if cmp -s "$1" "$2"; then
    return 0
  fi
  tr -d '\r' < "$1" > "$W/same_a"
  tr -d '\r' < "$2" > "$W/same_b"
  if ! cmp -s "$W/same_a" "$W/same_b"; then
    diff "$W/same_a" "$W/same_b" >&2 || true
    fail "$3"
  fi
}

# --- 4) code size budget (std/json/e2e/size/check_size.py) --------------------
# Runs in the background beside sections 1-3 and is joined at the end: it
# builds its probes into a CAS of its own (a temporary directory) and reads
# nothing the other steps write, so they share no files.
# budget.json has byte budgets for Mach-O and ELF only. On Windows only the
# `enc` probe is built: its `absent` list (an encode-only program links no
# decoder) is checked on PE too; `legacy` and `encdec` would only be built.
size_check() {
  case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) SIZE_ONLY="enc" ;;
    *) SIZE_ONLY="" ;;
  esac
  [ -z "$SIZE_ONLY" ] || echo "NOTE: std/json size: Windows builds the enc probe only (legacy and encdec have no PE budget and no absent list)"
  # A misspelled or missing --only name is a usage error (exit 2) instead of
  # checking nothing; run all three invocations inside one Python process.
  python3 -S - "$E2E/size/check_size.py" "$PIONC" "$SIZE_ONLY" <<'PYEOF' || fail "std/json code size budget"
import contextlib, importlib.util, io, sys
script, pionc, only = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("check_size", script)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
for label, args in (
    ("check_size.py --only no_such_probe", [script, pionc, "--only", "no_such_probe"]),
    ("check_size.py --only without a name", [script, pionc, "--only"]),
):
    sys.argv = args
    rc = 0
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            mod.main()
    except SystemExit as e:
        rc = e.code if isinstance(e.code, int) else 1
    if rc != 2:
        sys.stderr.write(f"FAIL: std/json e2e: {label}: exit {rc}, want 2\n")
        sys.exit(1)
sys.argv = [script, pionc] + (["--only", only] if only else [])
mod.main()
PYEOF
}
if command -v python3 >/dev/null 2>&1; then
  size_check > "$W/size.log" 2>&1 &
  SIZE_PID=$!
else
  echo "NOTE: std/json e2e: python3 not found; skipping the code size budget"
fi

# --- 1) fixture vs serde_json / Go / expected files -------------------------
APP="$W/derive_app.exe"
"$PIONC" build -o "$APP" "$E2E/app" || fail "build fixture"
"$APP" enc > "$W/enc.txt"
# Everything but the `f_*` (float) cases: byte-identical to serde_json. Floats
# are written as `Double::to_string` (+ `.0`), which differs from ryu in a few
# layouts (see oracle/README.md): Pion's own output is pinned instead, and the
# float corpus below checks round-trips and the rate of serde-identical text.
tr -d '\r' < "$W/enc.txt" > "$W/enc.lf.txt"
grep -v '^f_' "$E2E/oracle/serde.enc.txt" > "$W/serde.nofloat.txt"
grep -v '^f_' "$W/enc.lf.txt" > "$W/enc.nofloat.txt"
same "$W/serde.nofloat.txt" "$W/enc.nofloat.txt" "encode output differs from serde_json"
grep '^f_' "$W/enc.lf.txt" > "$W/enc.float.txt"
same "$E2E/expected.enc.floats.txt" "$W/enc.float.txt" "float encode output differs from expected.enc.floats.txt"
# Go: only the ids of go.enc.txt (integral / exponent floats, enums, tuples
# and chars are laid out differently by encoding/json, see oracle/README.md).
tr -d '\r' < "$E2E/oracle/go.enc.txt" > "$W/go.enc.txt"
awk -F'\t' '
  NR == FNR { enc[$1] = substr($0, length($1) + 2); next }
  {
    id = $1; want = substr($0, length(id) + 2); got = enc[id]
    if (got != want) {
      printf "FAIL: std/json e2e: Go parity %s: got '\''%s'\'' want '\''%s'\''\n", id, got, want > "/dev/stderr"
      exit 1
    }
  }
' "$W/enc.lf.txt" "$W/go.enc.txt" || exit 1
"$APP" dec > "$W/dec.txt"
same "$E2E/expected.dec.txt" "$W/dec.txt" "decode table differs"
[ "$(out_of "$APP" keys)" = "keys ok" ] || fail "derived key escaping differs from write_json_string: $(out_of "$APP" keys)"
# Structured float corpus (every normal power of two, the doubles around each
# power of ten, range boundaries, seeded random bits): every value round-trips,
# every serde text parses back exactly, and all 7,785 / 7,785 normal values are
# byte-for-byte identical to serde_json.
OUT=$(out_of "$APP" floats "$E2E/oracle/serde.floats.txt")
SUMMARY=$(printf '%s\n' "$OUT" | grep '^floats ' || true)
echo "json e2e: $SUMMARY"
# One summary line, every value round-trips and all normal values match serde.
[ "$SUMMARY" = "floats ok 7883 round-trip; normal identical to serde 7785 / 7785" ] || fail "float corpus: $SUMMARY"
"$APP" show > "$W/show.txt"
same "$E2E/expected.show.txt" "$W/show.txt" "Show output differs"
"$PIONC" build -o "$W/tree.exe" "$E2E/tree" || fail "build the FromTree fixture"
"$W/tree.exe" > "$W/tree.txt" || fail "FromTree fixture: $(cat "$W/tree.txt")"
same "$E2E/expected.tree.txt" "$W/tree.txt" "FromTree output differs"

if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$W/derive_app.wasm" "$E2E/app" || fail "build wasm32"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/derive_app.wasm" enc > "$W/wenc.txt"
  same "$W/enc.txt" "$W/wenc.txt" "wasm32 encode differs from native"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/derive_app.wasm" dec > "$W/wdec.txt"
  same "$E2E/expected.dec.txt" "$W/wdec.txt" "wasm32 decode differs"
  "$PIONC" build --target wasm32 -o "$W/tree.wasm" "$E2E/tree" || fail "build the FromTree fixture for wasm32"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/tree.wasm" > "$W/wtree.txt" || fail "wasm32 FromTree fixture: $(cat "$W/wtree.txt")"
  same "$E2E/expected.tree.txt" "$W/wtree.txt" "wasm32 FromTree output differs"
  FLOATS="$E2E/oracle/serde.floats.txt"
  if command -v cygpath >/dev/null 2>&1; then FLOATS=$(cygpath -m "$FLOATS"); fi
  WOUT=$(out_of node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/derive_app.wasm" floats "$FLOATS")
  [ "$WOUT" = "$OUT" ] || fail "wasm32 float corpus differs from native: $(printf '%s\n' "$WOUT" | grep '^floats' || true)"
else
  echo "NOTE: std/json e2e: node not found; skipping the Wasm32 derive run"
fi

# --- 2) across packages -------------------------------------------------------
# Every package directory of sections 2 and 3, made by one mkdir.
mkdir -p "$W/xp/aaa" "$W/xp/lib" "$W/xp/b" "$W/xp/c" "$W/xp/app/src" "$W/xp/tiny" "$W/xp/tapp/src" \
  "$W/xp/dlib" "$W/xp/dapp/src" "$W/xp/dstub/src" "$W/xp/alt" "$W/xp/plib" "$W/xp/papp/src" \
  "$W/xp/alt2" "$W/xp/qlib" "$W/xp/qlibapp/src" "$W/xp/glib" "$W/xp/glibapp/src" \
  "$W/xp/trlib" "$W/xp/trmid" "$W/xp/trapp/src" \
  "$W/xp/olib" "$W/xp/oapp/src" "$W/xp/iapp/src" \
  "$W/p/src" "$W/bad/src" "$W/ver/src"
# put <file>: `cat > file` for a here-document, in the shell.
put() {
  while IFS= read -r _l; do printf '%s\n' "$_l"; done > "$1"
}
# subst <file> <old> <new>: `sed 's/old/new/'` (first match on each line) for
# a literal <old>, in the shell instead of sed + mv.
subst() {
  _t=""
  while IFS= read -r _l; do
    case $_l in *"$2"*) _l=${_l%%"$2"*}$3${_l#*"$2"} ;; esac
    _t="$_t$_l
"
  done < "$1"
  printf '%s' "$_t" > "$1"
}
# swap_line <file> <old> <new>: `sed 's/^old$/new/'` for a literal <old>.
swap_line() {
  _t=""
  while IFS= read -r _l; do
    if [ "$_l" = "$2" ]; then _l=$3; fi
    _t="$_t$_l
"
  done < "$1"
  printf '%s' "$_t" > "$1"
}
write_toml() {
  name="$1"
  shift
  {
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\njson = { std = true }\nfmt = { std = true }\n' "$name"
    for d in "$@"; do printf '%s = { path = "../%s" }\n' "$d" "$d"; done
  } > "$W/xp/$name/pion.toml"
}
# `lib` depends on `aaa`, which no file imports and which comes before json and
# fmt. Its traits give `Int` and `String` methods with the names of the codecs;
# derived code means the ones of json and fmt.
put "$W/xp/aaa/pion.toml" <<'EOF'
[package]
name = "aaa"
version = "0.1.0"
EOF
put "$W/xp/aaa/aaa.pion" <<'EOF'
pub trait Put { fn write_json(self : Self, sb : StringBuilder) -> Unit }
impl Put for Int { fn write_json(self : Int, sb : StringBuilder) -> Unit { sb.write_string("aaa") } }
impl Put for String { fn write_json(self : String, sb : StringBuilder) -> Unit { sb.write_string("aaa") } }
pub trait Say { fn show(mut self : Self, sb : StringBuilder) -> Unit }
impl Say for Int { fn show(mut self : Int, sb : StringBuilder) -> Unit { sb.write_string("aaa") } }
impl Say for String { fn show(mut self : String, sb : StringBuilder) -> Unit { sb.write_string("aaa") } }
pub trait Take { fn read_json(n : Int) -> Self }
impl Take for Int { fn read_json(n : Int) -> Int { n } }
pub trait Take2 { fn read_json(n : Int) -> Self }
impl Take2 for Int { fn read_json(n : Int) -> Int { n } }
EOF
put "$W/xp/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"

[dependencies]
aaa = { path = "../aaa" }
json = { std = true }
fmt = { std = true }
EOF
put "$W/xp/lib/lib.pion" <<'EOF'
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

#derive(Json, Show)
#json(tag = "kind", rename_all = "snake_case")
pub enum Ev[T] {
  GotValue(Box[T])
  Idle
}

pub fn f1() -> Int { 1 }
pub fn f2() -> Int { 2 }
pub fn f3() -> Int { 3 }
pub fn f4() -> Int { 4 }
pub fn f5() -> Int { 5 }
EOF
for p in b c; do
  write_toml "$p" lib
  put "$W/xp/$p/$p.pion" <<EOF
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
put "$W/xp/app/src/main.pion" <<'EOF'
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
  let ev : lib::Ev[Int] = lib::Ev::GotValue(lib::Box::{ v: 1, vs: [] })
  let er : Result[lib::Ev[Int], json::DecodeError] = lib::Ev::from_json_str("{\"all\":[2],\"kind\":\"idle\"}")
  match er {
    Ok(e2) => io_println(world, ev.to_json_string() + " " + e2.show_string())
    Err(e) => io_println(world, e.to_string())
  }
  0
}
EOF
XP_WANT='{"r":{"rec-id":1,"tags":["b"],"n":2},"b":{"v":{"rec-id":1,"tags":["b"],"n":2},"all":[null,{"rec-id":1,"tags":["b"],"n":2}]}}
{"r":{"rec-id":1,"tags":["c"],"n":2},"b":{"v":{"rec-id":1,"tags":["c"],"n":2},"all":[null,{"rec-id":1,"tags":["c"],"n":2}]}}
Rec { id: 9, tags: [], n: 5 }
{"v":{"rec-id":1,"tags":["t"],"n":3},"all":[null]} Box { v: Rec { id: 1, tags: ["t"], n: 3 }, vs: [None] }
{"kind":"got_value","v":1,"all":[]} Idle'
"$PIONC" build -o "$W/xp_app.exe" "$W/xp/app" || fail "cross-package build"
[ "$(out_of "$W/xp_app.exe")" = "$XP_WANT" ] || fail "cross-package output: $(out_of "$W/xp_app.exe")"
if command -v nm >/dev/null 2>&1; then
  # Non-generic derived impls of `lib::Rec` exist once in the program.
  # One nm, both counts (lines matching each name, as `grep -c`).
  n=$(nm "$W/xp_app.exe" | awk '/WriteJson_N3_Rec_M11_write_ujson/ { w++ } /FromJson_N3_Rec_M10_read_ujson/ { r++ } END { print w + 0, r + 0 }')
  [ "${n% *}" = "1" ] || fail "lib::Rec write_json symbols: ${n% *} (want 1)"
  [ "${n#* }" = "1" ] || fail "lib::Rec read_json symbols: ${n#* } (want 1)"
else
  echo "NOTE: std/json e2e: nm not found; skipping the single-copy symbol check"
fi
STUB=$(grep -l 'struct Rec' "$PION_CACHE_DIR"/sig/*.pionstub 2>/dev/null | head -1 || true)
[ -n "$STUB" ] || fail "lib has no .pionstub (expected the stub path)"
STUB_TXT=$(cat "$STUB")
expect "$STUB_TXT" '#derive(Json, Show)' "stub keeps the derive"
expect "$STUB_TXT" '#json(rename = "rec-id")' "stub keeps #json attributes"
expect "$STUB_TXT" '#json(default = 5)' "stub keeps #json default"
expect "$STUB_TXT" '#json(rename_all = "snake_case", tag = "kind")' "stub keeps the container #json"
# Rebuild after touching only `b`: `lib` comes from its `.pionstub`.
printf '\n// touched\n' >> "$W/xp/b/b.pion"
"$PIONC" build -o "$W/xp_app2.exe" "$W/xp/app" || fail "cross-package rebuild"
[ "$(out_of "$W/xp_app2.exe")" = "$XP_WANT" ] || fail "cross-package output after rebuild"
# Changing a #json attribute of `lib` changes what dependents print.
subst "$W/xp/lib/lib.pion" 'rename = "rec-id"' 'rename = "rid"'
"$PIONC" build -o "$W/xp_app3.exe" "$W/xp/app" || fail "rebuild after #json change"
expect "$(out_of "$W/xp_app3.exe")" '"rid":1' "dependents see the new key"
# So does changing a container #json (rename_all of a generic tagged enum).
subst "$W/xp/lib/lib.pion" 'rename_all = "snake_case"' 'rename_all = "kebab-case"'
"$PIONC" build -o "$W/xp_app4.exe" "$W/xp/app" || fail "rebuild after container #json change"
expect "$(out_of "$W/xp_app4.exe")" '"kind":"got-value"' "dependents see the new rename_all"
# A small library (no stub: dependents read its source).
write_toml tiny
put "$W/xp/tiny/tiny.pion" <<'EOF'
import "json"

#derive(Json)
pub enum Kind {
  On
  Off(Int)
}
EOF
write_toml tapp tiny
put "$W/xp/tapp/src/main.pion" <<'EOF'
import "tiny"
import "json"

pub fn main(world : World) -> Int {
  io_println(world, json::to_string(tiny::Kind::Off(3)) + json::to_string(tiny::Kind::On))
  0
}
EOF
"$PIONC" build -o "$W/tapp.exe" "$W/xp/tapp" || fail "small library build"
[ "$(out_of "$W/tapp.exe")" = '{"Off":3}"On"' ] || fail "small library output: $(out_of "$W/tapp.exe")"
# A pub generic derived type whose `#json(default = ...)` reaches private
# functions, constants and types of a multi-file package with top-level `let`s,
# where another file binds the same alias `x` to another package: dependents
# link the type's private `d__default_*` helpers (no re-monomorphization, which
# a package with constants refuses: it was an `unresolved CItem` ICE) and load
# the package from a `.pionstub` that type-checks (it used to fold `dflt` to
# `-> Unit` and keep `x::show` unrenamed, so every build re-checked the source).
write_toml dlib
put "$W/xp/dlib/a.pion" <<'EOF'
import "json"
import "fmt" as x

let DV : String = "c"

enum Mode {
  A
  B(String)
}

struct H {
  s : String
}

fn H::get(self : H) -> String {
  match Mode::B(self.s) {
    A => "a"
    B(t) => t
  }
}

fn dflt() -> String {
  x::show(7)
}

fn fill[A](a : A) -> Array[A] {
  [a, a]
}

#derive(Json, Show)
pub struct P[T] {
  #json(default = x::show(5) + dflt())
  pub v : String
  #json(default = DV + H::{ s: "h" }.get())
  pub w : String
  #json(default = fill(dflt()))
  pub ws : Array[String]
  pub x : Option[T]
}
EOF
put "$W/xp/dlib/z.pion" <<'EOF'
import "json" as x

let K : Int = 1

pub fn enc(n : Int) -> String {
  x::to_string(n + K)
}
EOF
write_toml dapp dlib
put "$W/xp/dapp/src/main.pion" <<'EOF'
import "dlib"
import "json"

let K : Int = 99

let DV : String = "W"

enum Mode {
  A
  B(String)
}

fn dflt() -> String {
  "WRONG"
}

struct H {
  t : Int
}

pub fn main(world : World) -> Int {
  let r : Result[dlib::P[Int], json::DecodeError] = dlib::P::from_json_str("{\"x\":4}")
  match r {
    Ok(p) => io_println(world, p.to_json_string() + " " + p.show_string())
    Err(e) => io_println(world, e.to_string())
  }
  let m = match Mode::B(dflt()) {
    A => ""
    B(s) => s
  }
  io_println(world, m + DV + H::{ t: K }.t.to_string() + dlib::enc(1))
  0
}
EOF
DA_WANT='{"v":"57","w":"ch","ws":["7","7"],"x":4} P { v: "57", w: "ch", ws: ["7", "7"], x: Some(4) }
WRONGW992'
"$PIONC" build -o "$W/dapp.exe" "$W/xp/dapp" || fail "generic #json(default) dependent build"
[ "$(out_of "$W/dapp.exe")" = "$DA_WANT" ] || fail "generic #json(default) dependent output: $(out_of "$W/dapp.exe")"
STUB=$(grep -l 'pub struct P\[T\]' "$PION_CACHE_DIR"/sig/*.pionstub 2>/dev/null | head -1 || true)
[ -n "$STUB" ] || fail "dlib has no .pionstub"
STUB_TXT=$(cat "$STUB")
expect "$STUB_TXT" 'fn dflt() -> String {' "stub keeps the private function a default reaches"
expect "$STUB_TXT" 'let DV : String = "c"' "stub keeps the private constant a default reaches"
expect "$STUB_TXT" '__pion_al_0::show(5)' "stub renames the default's shadowed alias"
# The stub itself type-checks as a package (no silent fallback to the source).
printf '[package]\nname = "dlib"\n\n[dependencies]\njson = { std = true }\nfmt = { std = true }\n' > "$W/xp/dstub/pion.toml"
grep -v '^// @pion' "$STUB" | sed 's#/\*@loc[^*]*\*/##' > "$W/xp/dstub/src/lib.pion"
OUT=$("$PIONC" check --json "$W/xp/dstub" 2>&1) || fail "dlib .pionstub does not type-check: $OUT"
printf '\n// touched\n' >> "$W/xp/dapp/src/main.pion"
"$PIONC" build -o "$W/dapp2.exe" "$W/xp/dapp" || fail "generic #json(default) rebuild from the stub"
[ "$(out_of "$W/dapp2.exe")" = "$DA_WANT" ] || fail "generic #json(default) output after rebuild"
OUT=$(PION_STRICT_STUB=1 PION_CACHE_DIR="$W/cas_strict" "$PIONC" build --release -o "$W/dapp3.exe" "$W/xp/dapp" 2>&1) ||
  fail "generic #json(default) PION_STRICT_STUB=1 --release build: $OUT"
[ "$(out_of "$W/dapp3.exe")" = "$DA_WANT" ] || fail "generic #json(default) PION_STRICT_STUB=1 --release output"
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$W/dapp.wasm" "$W/xp/dapp" || fail "generic #json(default) wasm32 build"
  [ "$(out_of node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/dapp.wasm")" = "$DA_WANT" ] || fail "generic #json(default) wasm32 output"
fi
# `#derive(FromTree)` across packages: `read_tree` has the tree as its type
# parameter, so a dependent makes its own copy, which calls the library's
# private `d__default_*` and other packages' `read_tree` / `read_tree_list`.
write_toml trlib
put "$W/xp/trlib/a.pion" <<'EOF'
import "json" as j
import "fmt" as x

let BASE : Int = 40

fn dflt() -> String {
  x::show(BASE + 2)
}

#derive(FromTree)
pub struct Item {
  pub name : String
  #json(default = dflt())
  pub note : String
}

#derive(FromTree)
#json(entry)
pub struct Row {
  pub key : String
  pub item : Item
}

pub fn parsed(t : String) -> j::JsonValue {
  match j::parse(t) {
    Ok(v) => v
    Err(e) => panic(e)
  }
}
EOF
put "$W/xp/trlib/z.pion" <<'EOF'
import "json" as x

pub fn enc(n : Int) -> String {
  x::to_string(n)
}
EOF
write_toml trmid trlib
put "$W/xp/trmid/b.pion" <<'EOF'
import "trlib"
import "json"

#derive(FromTree)
#json(rename_all = "camelCase")
pub struct Page {
  pub top_item : trlib::Item
  pub opt : Option[trlib::Item]
  pub items : ImmArray[trlib::Item]
  pub rows : ImmArray[trlib::Row]
}
EOF
write_toml trapp trmid trlib
put "$W/xp/trapp/src/main.pion" <<'EOF'
import "trmid"
import "trlib"

fn dflt() -> String {
  "WRONG"
}

fn text(i : trlib::Item) -> String {
  i.name + "/" + i.note
}

pub fn main(world : World) -> Int {
  let v = trlib::parsed("{\"topItem\":{\"name\":\"t\"},\"items\":[{\"note\":\"n\"},3],\"rows\":{\"k\":{\"name\":\"r\"}}}")
  let p = trmid::Page::read_tree(Some(v), None)
  let q = trmid::Page::read_tree(Some(v), Some((v, p)))
  for d in [p, q] {
    let out = [text(d.top_item), if d.opt is None { "-" } else { "+" }]
    for i in d.items {
      out.push(text(i))
    }
    for r in d.rows {
      out.push(r.key + ":" + text(r.item))
    }
    io_println(world, out.join(" ") + trlib::enc(1) + (if dflt() == "WRONG" { "" } else { "?" }))
  }
  0
}
EOF
TR_WANT='t/42 - /n /42 k:r/421
t/42 - /n /42 k:r/421'
"$PIONC" build -o "$W/trapp.exe" "$W/xp/trapp" || fail "FromTree dependent build"
[ "$(out_of "$W/trapp.exe")" = "$TR_WANT" ] || fail "FromTree dependent output: $(out_of "$W/trapp.exe")"
OUT=$(PION_STRICT_STUB=1 PION_CACHE_DIR="$W/cas_strict" "$PIONC" build --release -o "$W/trapp2.exe" "$W/xp/trapp" 2>&1) ||
  fail "FromTree PION_STRICT_STUB=1 --release build: $OUT"
[ "$(out_of "$W/trapp2.exe")" = "$TR_WANT" ] || fail "FromTree PION_STRICT_STUB=1 --release output"

# `#derive(ToTree)` + `#json(keep_default)` across packages (native and wasm32):
# A defines pub generic struct, hand-written wrapper interop, adjacent enum,
# omit_default + keep_default; B imports A and encodes to both `JsonValue` and
# a custom `TreeBuild` tree, then round-trips through `FromTree`.
mkdir -p "$W/xp/ttlib" "$W/xp/ttapp/src"
write_toml ttlib
put "$W/xp/ttlib/a.pion" <<'EOF'
import "json"

pub struct Rows[T] {
  pub items : Array[T]
}

pub fn Rows::to_tree[T, B : json::TreeBuild](self : Rows[T], f : (T) -> B) -> B {
  let out : Array[B] = Array::with_capacity(self.items.length())
  for x in self.items {
    out.push(f(x))
  }
  B::tree_array(out)
}

pub struct Fields[T] {
  pub pairs : Array[(String, T)]
}

pub fn Fields::to_tree[T, B : json::TreeBuild](self : Fields[T], f : (T) -> B) -> B {
  let out : Array[(String, B)] = Array::with_capacity(self.pairs.length())
  for p in self.pairs {
    out.push((p.0, f(p.1)))
  }
  B::tree_object(out)
}

#derive(ToTree, FromTree)
#json(rename_all = "camelCase", omit_default)
pub struct Card {
  pub card_id : Int
  #json(keep_default)
  pub opt_keep : Option[String]
  pub opt_omit : Option[Int]
  #json(default = 5)
  pub limit_n : Int
  #json(default = [])
  pub tags : ImmArray[String]
  #json(skip, default = 0UL)
  pub raw_id : UInt64
}

#derive(ToTree, FromTree)
#json(tag = "kind", content = "data", rename_all = "snake_case")
pub enum Event[T] {
  Ping
  One(T)
}

#derive(ToTree)
pub struct Boxed[T] {
  pub rows : Rows[T]
  pub fields : Fields[T]
  pub arr : Array[T]
  pub imm : ImmArray[T]
  pub map : Map[String, T]
  pub opt : Option[T]
  pub ch : Char
  pub b8 : Byte
  pub i8 : Int8
  pub u32 : UInt
  pub f32 : Float
}

#derive(ToTree)
#json(tag = "t", content = "c")
pub enum AdjMulti {
  Empty
  Single(Int)
  Pair(String, Bool)
}

#derive(ToTree)
pub enum Ext {
  Idle
  Msg(String)
  Pos(Int, Int)
}

#derive(Json, ToTree)
#json(omit_default)
pub struct Shared {
  #json(keep_default)
  pub keep_me : Option[Int]
  pub drop_me : Option[Int]
  #json(default = 0.0)
  pub ratio : Double
  #json(default = Map([]))
  pub meta : Map[String, Int]
}
EOF
write_toml ttapp ttlib
put "$W/xp/ttapp/src/main.pion" <<'EOF'
import "json"
import "ttlib"

enum BaseJson {
  BNull
  BBool(Bool)
  BInt(Int64)
  BDouble(Double)
  BStr(String)
  BArr(Array[BaseJson])
  BObj(Array[(String, BaseJson)])
}

impl json::TreeBuild for BaseJson {
  fn tree_null() -> BaseJson { BNull }
  fn tree_bool(v : Bool) -> BaseJson { BBool(v) }
  fn tree_int(v : Int) -> BaseJson { BInt(v.to_int64()) }
  fn tree_int64(v : Int64) -> BaseJson { BInt(v) }
  fn tree_double(v : Double) -> BaseJson { BDouble(v) }
  fn tree_string(v : String) -> BaseJson { BStr(v) }
  fn tree_array(items : Array[BaseJson]) -> BaseJson { BArr(items) }
  fn tree_object(fields : Array[(String, BaseJson)]) -> BaseJson { BObj(fields) }
}

fn b2j(v : BaseJson) -> json::JsonValue {
  match v {
    BNull => json::JNull
    BBool(b) => json::JBool(b)
    BInt(n) => json::JInt(n)
    BDouble(d) => json::JFloat(d)
    BStr(s) => json::JStr(s)
    BArr(xs) => {
      let out : Array[json::JsonValue] = Array::with_capacity(xs.length())
      for x in xs { out.push(b2j(x)) }
      json::JArr(out)
    }
    BObj(fs) => {
      let out : Array[json::JsonField] = Array::with_capacity(fs.length())
      for f in fs { out.push(json::JsonField::{ key: f.0, value: b2j(f.1) }) }
      json::JObj(out)
    }
  }
}

pub fn main(world : World) -> Int {
  let c0 = ttlib::Card::{ card_id: 7, opt_keep: None, opt_omit: None, limit_n: 5, tags: ImmArray::new(), raw_id: 99UL }
  let j0 : json::JsonValue = c0.to_tree()
  let b0 : BaseJson = c0.to_tree()
  let back0 = ttlib::Card::read_tree(Some(j0), None)
  let ev : ttlib::Event[ttlib::Card] = ttlib::Event::One(c0)
  let ej : json::JsonValue = ev.to_tree(fn(c) { c.to_tree() })
  let eb : BaseJson = ev.to_tree(fn(c) { c.to_tree() })
  let back_ev : Option[ttlib::Event[ttlib::Card]] = ttlib::Event::read_tree(Some(ej), None, fn(v, p) { Some(ttlib::Card::read_tree(v, p)) })
  let ok_ev = match back_ev { Some(ttlib::Event::One(x)) => x.card_id == 7 && x.limit_n == 5 && x.opt_keep is None, _ => false }
  let m : Map[String, Int] = Map()
  m["z"] = 3
  m["a"] = 1
  m["m"] = 2
  let bx = ttlib::Boxed::{
    rows: ttlib::Rows::{ items: [1, 2] },
    fields: ttlib::Fields::{ pairs: [("a", 3)] },
    arr: [4],
    imm: [5].take_imm(),
    map: m,
    opt: Some(6),
    ch: 'z',
    b8: 7.to_byte(),
    i8: 8.to_int8(),
    u32: 10U,
    f32: 0.5.to_float(),
  }
  let bxj : json::JsonValue = bx.to_tree(fn(x) { json::JsonValue::tree_int(x) })
  let am1 : json::JsonValue = ttlib::AdjMulti::Empty.to_tree()
  let am2 : json::JsonValue = ttlib::AdjMulti::Single(3).to_tree()
  let am3 : json::JsonValue = ttlib::AdjMulti::Pair("hi", true).to_tree()
  let ex1 : json::JsonValue = ttlib::Ext::Idle.to_tree()
  let ex2 : json::JsonValue = ttlib::Ext::Msg("m").to_tree()
  let ex3 : json::JsonValue = ttlib::Ext::Pos(1, 2).to_tree()
  let sh = ttlib::Shared::{ keep_me: None, drop_me: None, ratio: 0.0, meta: Map() }
  let shj : json::JsonValue = sh.to_tree()
  io_println(world, json::stringify(j0))
  io_println(world, json::stringify(b2j(b0)) + " " + back0.card_id.to_string() + "/" + back0.limit_n.to_string())
  io_println(world, json::stringify(ej) + " " + (if json::stringify(b2j(eb)) == json::stringify(ej) && ok_ev { "ok" } else { "bad" }))
  io_println(world, json::stringify(bxj))
  io_println(world, json::stringify(am1) + " " + json::stringify(am2) + " " + json::stringify(am3))
  io_println(world, json::stringify(ex1) + " " + json::stringify(ex2) + " " + json::stringify(ex3))
  io_println(world, json::stringify(shj) + " " + json::to_string(sh))
  0
}
EOF
TT_WANT='{"cardId":7,"optKeep":null}
{"cardId":7,"optKeep":null} 7/5
{"kind":"one","data":{"cardId":7,"optKeep":null}} ok
{"rows":[1,2],"fields":{"a":3},"arr":[4],"imm":[5],"map":{"a":1,"m":2,"z":3},"opt":6,"ch":"z","b8":7,"i8":8,"u32":10,"f32":0.5}
{"t":"Empty"} {"t":"Single","c":3} {"t":"Pair","c":["hi",true]}
"Idle" {"Msg":"m"} {"Pos":[1,2]}
{"keep_me":null} {"keep_me":null}'
"$PIONC" build -o "$W/ttapp.exe" "$W/xp/ttapp" || fail "ToTree dependent build"
[ "$(out_of "$W/ttapp.exe")" = "$TT_WANT" ] || fail "ToTree dependent output: $(out_of "$W/ttapp.exe")"
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$W/ttapp.wasm" "$W/xp/ttapp" || fail "ToTree wasm32 build"
  [ "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/ttapp.wasm")" = "$TT_WANT" ] || fail "ToTree wasm32 output mismatch"
fi
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$W/trapp.wasm" "$W/xp/trapp" || fail "FromTree dependent wasm32 build"
  [ "$(out_of node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/trapp.wasm")" = "$TR_WANT" ] || fail "FromTree dependent wasm32 output"
fi
# `omit_default` across packages: what the encoder leaves out is what the
# decoder puts back, for generic and non-generic types, whether the attribute
# is on the field or on the type, and wherever the omitted fields stand (the
# `,` rules). `-0.0` and NaN are not lost next to a `0.0` default, alone or
# inside another type. The JSON decides, not `==`: `Map`, a type without `Eq`
# and a type parameter have none, and `Loose`'s says yes to everything. `Id` has hand-written inherent `write_json` /
# `read_json`: derived code uses them as the field's codec.
write_toml olib
put "$W/xp/olib/a.pion" <<'EOF'
import "json"

fn seven() -> Int {
  7
}

pub struct Id {
  pub n : Int
}

pub fn Id::write_json(self : Id, sb : StringBuilder) -> Unit {
  json::write_json_string(sb, if self.n == 1 { "i" } else { "ii" })
}

pub fn Id::read_json(r : json::Reader) -> Result[Id, json::DecodeError] {
  let s = r.read_string()?
  Ok(Id::{ n: s.length() })
}

#derive(Json, Eq)
pub struct At {
  pub x : Double
}

/// Leading, middle and last fields may all be left out.
#derive(Json)
#json(rename_all = "camelCase", omit_default)
pub struct Opt[T] {
  pub first : Option[T]
  #json(default = seven())
  pub num_a : Int
  pub id : Id
  #json(default = [])
  pub tags : ImmArray[String]
  #json(default = Some(1))
  pub one : Option[Int]
  pub last : Option[Array[T]]
}

/// Its `==` cannot tell two values apart.
#derive(Json)
pub struct Loose {
  pub n : Int
}

impl Eq for Loose {
  fn equal(self : Loose, other : Loose) -> Bool {
    true
  }
}

#derive(Json)
pub struct NoEq {
  pub n : Int
}

fn one_entry() -> Map[String, UInt] {
  Map([("k", 1U)])
}

/// Types with no `==`, or one that does not say what JSON does. The type
/// parameter `Int` is not the built-in type.
#derive(Json)
#json(omit_default)
pub struct Any[T, Int] {
  #json(default = Map([]))
  pub m : Map[String, UInt]
  #json(default = one_entry())
  pub m1 : Map[String, UInt]
  #json(default = NoEq::{ n: 1 })
  pub no_eq : NoEq
  #json(default = Loose::{ n: 1 })
  pub loose : Loose
  #json(default = [Loose::{ n: 1 }])
  pub looses : Array[Loose]
  #json(default = [])
  pub ts : Array[T]
  #json(default = [])
  pub its : ImmArray[Option[T]]
  #json(default = Some([]))
  pub ot : Option[Array[Int]]
}

/// Every field may be left out: `{}`.
#derive(Json)
pub struct All {
  #json(omit_default, default = 0.0)
  pub d : Double
  #json(default = At::{ x: 0.0 }, omit_default)
  pub at : At
  #json(omit_default, default = [0.0])
  pub ds : Array[Double]
}
EOF
write_toml oapp olib
put "$W/xp/oapp/src/main.pion" <<'EOF'
import "olib"
import "json"

#derive(Json)
#json(omit_default)
struct Pay {
  a : Option[Int]
  #json(skip)
  hidden : Option[Int]
  #json(default = Double::from_bits(0x7ff8000000000000L))
  nan : Double
}

/// The tag is spliced into a payload object that may be empty.
#derive(Json)
#json(tag = "t")
enum Ev {
  P(Pay)
  Q
}

fn show_opt(world : World, v : olib::Opt[Int]) -> Unit {
  let t = v.to_json_string()
  let back : Result[olib::Opt[Int], json::DecodeError] = olib::Opt::from_json_str(t)
  let same = match back {
    Ok(w) => w.to_json_string() == t && w.num_a == v.num_a && w.tags == v.tags && w.one == v.one && w.first == v.first && w.last == v.last
    Err(_) => false
  }
  let tree = match json::parse(t) {
    Ok(j) => json::stringify(j) == t
    Err(_) => false
  }
  io_println(world, t + (if same { " back" } else { " LOST" }) + (if tree { " tree" } else { " TREE" }))
}

fn show_all(world : World, d : Double, x : Double, y : Double) -> Unit {
  let v = olib::All::{ d: d, at: olib::At::{ x: x }, ds: [y] }
  let t = json::to_string(v)
  let back : Result[olib::All, json::DecodeError] = json::from_str(t)
  let same = match back {
    Ok(w) => w.d.to_bits() == d.to_bits() && w.at.x.to_bits() == x.to_bits() && w.ds[0].to_bits() == y.to_bits()
    Err(_) => false
  }
  io_println(world, t + (if same { " back" } else { " LOST" }))
}

fn show_any(world : World, v : olib::Any[olib::NoEq, Double]) -> Unit {
  let t = v.to_json_string()
  let back : Result[olib::Any[olib::NoEq, Double], json::DecodeError] = olib::Any::from_json_str(t)
  let same = match back {
    Ok(w) => w.to_json_string() == t && w.m.length() == v.m.length() && w.m1.length() == v.m1.length() && w.no_eq.n == v.no_eq.n && w.loose.n == v.loose.n && w.looses[0].n == v.looses[0].n && w.ts.length() == v.ts.length() && w.its.length() == v.its.length() && w.ot == v.ot
    Err(_) => false
  }
  io_println(world, t + (if same { " back" } else { " LOST" }))
}

pub fn main(world : World) -> Int {
  show_opt(world, olib::Opt::{ first: None, num_a: 7, id: olib::Id::{ n: 2 }, tags: [], one: Some(1), last: None })
  show_opt(world, olib::Opt::{ first: Some(4), num_a: 8, id: olib::Id::{ n: 1 }, tags: ["a"], one: None, last: Some([1, 2]) })
  show_opt(world, olib::Opt::{ first: None, num_a: 0, id: olib::Id::{ n: 2 }, tags: [], one: Some(2), last: Some([]) })
  show_all(world, 0.0, 0.0, 0.0)
  show_all(world, -0.0, 0.0, 0.0)
  show_all(world, 0.0, -0.0, 0.0)
  show_all(world, 0.0, 0.0, -0.0)
  show_all(world, 1.5, 2.5, 3.5)
  let nan = Double::from_bits(0x7ff8000000000000L)
  let evs = [Ev::P(Pay::{ a: None, hidden: Some(1), nan: nan }), Ev::P(Pay::{ a: None, hidden: None, nan: 0.5 }), Ev::Q]
  io_println(world, json::array_to_string(evs))
  let l1 = olib::Loose::{ n: 1 }
  let l2 = olib::Loose::{ n: 2 }
  show_any(world, olib::Any::{ m: Map([]), m1: Map([("k", 1U)]), no_eq: olib::NoEq::{ n: 1 }, loose: l1, looses: [l1], ts: [], its: [], ot: Some([]) })
  show_any(world, olib::Any::{ m: Map([("a", 2U)]), m1: Map([("k", 2U)]), no_eq: olib::NoEq::{ n: 2 }, loose: l2, looses: [l2], ts: [olib::NoEq::{ n: 3 }], its: [None], ot: Some([-0.0]) })
  show_any(world, olib::Any::{ m: Map([]), m1: Map([]), no_eq: olib::NoEq::{ n: 1 }, loose: l2, looses: [l1], ts: [], its: [], ot: None })
  0
}
EOF
OA_WANT='{"id":"ii"} back tree
{"first":4,"numA":8,"id":"i","tags":["a"],"one":null,"last":[1,2]} back tree
{"numA":0,"id":"ii","one":2,"last":[]} back tree
{} back
{"d":-0.0} back
{"at":{"x":-0.0}} back
{"ds":[-0.0]} back
{"d":1.5,"at":{"x":2.5},"ds":[3.5]} back
[{"t":"P"},{"t":"P","nan":0.5},{"t":"Q"}]
{} back
{"m":{"a":2},"m1":{"k":2},"no_eq":{"n":2},"loose":{"n":2},"looses":[{"n":2}],"ts":[{"n":3}],"its":[null],"ot":[-0.0]} back
{"m1":{},"loose":{"n":2},"ot":null} back'
OUT=$(PION_STRICT_STUB=1 PION_CACHE_DIR="$W/cas_strict" "$PIONC" build --release -o "$W/oapp.exe" "$W/xp/oapp" 2>&1) ||
  fail "omit_default PION_STRICT_STUB=1 --release build: $OUT"
[ "$(out_of "$W/oapp.exe")" = "$OA_WANT" ] || fail "omit_default output: $(out_of "$W/oapp.exe")"
STUB=$(grep -l 'pub struct Opt\[T\]' "$W/cas_strict"/sig/*.pionstub 2>/dev/null | head -1 || true)
[ -n "$STUB" ] || fail "olib has no .pionstub"
STUB_TXT=$(cat "$STUB")
expect "$STUB_TXT" '#json(rename_all = "camelCase", omit_default)' "stub keeps a container omit_default"
expect "$STUB_TXT" '#json(default = 0.0, omit_default)' "stub keeps a field omit_default"
expect "$STUB_TXT" 'fn seven() -> Int {' "stub keeps what an omitted default reaches"
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$W/oapp.wasm" "$W/xp/oapp" || fail "omit_default wasm32 build"
  [ "$(out_of node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/oapp.wasm")" = "$OA_WANT" ] || fail "omit_default wasm32 output"
fi
# Turning the attribute off in the library changes what dependents print.
subst "$W/xp/olib/a.pion" '#json(rename_all = "camelCase", omit_default)' '#json(rename_all = "camelCase")'
"$PIONC" build -o "$W/oapp2.exe" "$W/xp/oapp" || fail "rebuild without omit_default"
expect "$(out_of "$W/oapp2.exe")" '{"first":null,"numA":7,"id":"ii"' "dependents see omit_default removed"
# What `omit_default` left out reads back as it was, and so does the `null` of
# data written before (`Kept`); without the attribute the output is as before
# (`Old`). `ImmArray`: empty, nested, and an error in the middle of one names
# the element, as for `Array`.
write_toml iapp
put "$W/xp/iapp/src/main.pion" <<'EOF'
import "json"

#derive(Json)
#json(omit_default)
struct Kept {
  a : Option[Int]
  #json(default = [])
  xs : ImmArray[Int]
  b : Option[ImmArray[Int]]
}

/// `==` decides here, so `None` is not taken for the default `Some(None)`.
#derive(Json)
struct Two {
  #json(omit_default, default = Some(None))
  o : Option[Option[Int]]
}

#derive(Json)
struct Old {
  a : Option[Int]
  xs : ImmArray[Int]
  b : Option[ImmArray[Int]]
}

#derive(Json)
struct Cell {
  n : Int
  tags : ImmArray[String]
}

#derive(Json)
struct Grid {
  rows : ImmArray[ImmArray[Cell]]
}

fn kept(text : String) -> String {
  let got : Result[Kept, json::DecodeError] = json::from_str(text)
  match got {
    Ok(v) => json::to_string(v) + " a=" + (if v.a.is_some() { "some" } else { "none" }) + " xs=" + v.xs.length().to_string() + " b=" + (if v.b.is_some() { "some" } else { "none" })
    Err(e) => e.path() + ": " + e.reason
  }
}

fn two(o : Option[Option[Int]]) -> String {
  let t = json::to_string(Two::{ o: o })
  let got : Result[Two, json::DecodeError] = json::from_str(t)
  match got {
    Ok(v) => t + (if v.o == o { " back" } else { " LOST" })
    Err(e) => e.path() + ": " + e.reason
  }
}

fn old(text : String) -> String {
  let got : Result[Old, json::DecodeError] = json::from_str(text)
  match got {
    Ok(v) => json::to_string(v)
    Err(e) => e.path() + ": " + e.reason
  }
}

fn grid(text : String) -> String {
  let got : Result[Grid, json::DecodeError] = json::from_str(text)
  match got {
    Ok(v) => json::to_string(v)
    Err(e) => e.path() + ": " + e.reason
  }
}

pub fn main(world : World) -> Int {
  for t in ["{}", "{\"a\":null,\"xs\":[],\"b\":null}", "{\"b\":[]}", "{\"a\":1,\"xs\":[1,2],\"b\":[3]}", "{\"xs\":null}", "{\"xs\":[1,\"x\",3]}", "{\"b\":[1,2"] {
    io_println(world, kept(t))
  }
  for t in ["{\"a\":null,\"xs\":[],\"b\":null}", "{\"xs\":[]}", "{\"a\":null}"] {
    io_println(world, old(t))
  }
  for t in ["{\"rows\":[]}", "{\"rows\":[[],[{\"n\":1,\"tags\":[]},{\"n\":2,\"tags\":[\"a\",\"b\"]}]]}", "{\"rows\":[[{\"n\":1,\"tags\":[]}],[{\"n\":2,\"tags\":[\"a\",7]}]]}", "{\"rows\":[[{\"n\":1,\"tags\":[]},{\"tags\":[]}]]}", "{\"rows\":[[{\"n\":1,\"tags\":[]}]"] {
    io_println(world, grid(t))
  }
  for o in [None, Some(None), Some(Some(3))] {
    io_println(world, two(o))
  }
  0
}
EOF
IA_WANT='{} a=none xs=0 b=none
{} a=none xs=0 b=none
{"b":[]} a=none xs=0 b=some
{"a":1,"xs":[1,2],"b":[3]} a=some xs=2 b=some
$.xs: expected array, found null
$.xs[1]: expected integer (Int), found string
$.b: expected '\'','\'' or '\'']'\'' in array
{"a":null,"xs":[],"b":null}
{"a":null,"xs":[],"b":null}
$: missing key `xs`
{"rows":[]}
{"rows":[[],[{"n":1,"tags":[]},{"n":2,"tags":["a","b"]}]]}
$.rows[1][0].tags[1]: expected string, found number
$.rows[0][1]: missing key `n`
$.rows: expected '\'','\'' or '\'']'\'' in array
{"o":null} back
{} back
{"o":3} back'
"$PIONC" build --release -o "$W/iapp.exe" "$W/xp/iapp" || fail "ImmArray and null build"
[ "$(out_of "$W/iapp.exe")" = "$IA_WANT" ] || fail "ImmArray and null output: $(out_of "$W/iapp.exe")"
# One file derives `Show` from `fmt`, a sibling file imports `alt` (another
# `Show` provider) for something else: the merged `.pionstub` has both imports,
# `// @pion-derive-imports` keeps the type's own, and under PION_STRICT_STUB=1
# the stub must type-check the way dependents load it (no silent source
# fallback). Two providers in one file stay `E_DERIVE_AMBIGUOUS_PROVIDER`.
write_toml alt
put "$W/xp/alt/alt.pion" <<'EOF'
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}

pub fn other() -> Int {
  7
}
EOF
write_toml plib alt
put "$W/xp/plib/a.pion" <<'EOF'
import "fmt"

#derive(Show)
pub struct Rec[T] {
  pub v : T
}
EOF
put "$W/xp/plib/z.pion" <<'EOF'
import "alt"

pub fn z() -> Int {
  alt::other()
}
EOF
write_toml papp plib
put "$W/xp/papp/src/main.pion" <<'EOF'
import "plib"

pub fn main(world : World) -> Int {
  io_println(world, plib::Rec::{ v: plib::z() }.show_string())
  0
}
EOF
OUT=$(PION_STRICT_STUB=1 PION_CACHE_DIR="$W/cas_strict" "$PIONC" build -o "$W/papp.exe" "$W/xp/papp" 2>&1) ||
  fail "per-file derive provider under PION_STRICT_STUB=1: $OUT"
[ "$(out_of "$W/papp.exe")" = 'Rec { v: 7 }' ] || fail "per-file derive provider output: $(out_of "$W/papp.exe")"
STUB=$(grep -l 'pub struct Rec\[T\]' "$W/cas_strict"/sig/*.pionstub 2>/dev/null | head -1 || true)
[ -n "$STUB" ] || fail "plib has no .pionstub"
STUB_TXT=$(cat "$STUB")
expect "$STUB_TXT" '^// @pion-derive-imports Rec|fmt$' "stub records the derived type's own imports"
{
  printf 'import "alt"\n'
  sed 's/Rec/Rec2/' "$W/xp/plib/a.pion"
} > "$W/xp/plib/b.pion"
OUT=$("$PIONC" check --json "$W/xp/plib" 2>&1 || true)
expect "$OUT" 'E_DERIVE_AMBIGUOUS_PROVIDER' "two providers in one file"
# Which package a pub derived type's `Show` comes from is part of its API:
# `.pionsig` names it (`// @pion-derive-provider`), so swapping the provider
# import invalidates a dependent's warm `pionc check` exactly like a cold one,
# while renaming the alias leaves the `.pionsig` byte-identical. Round 1 uses
# a package with only a non-generic derived type: nothing else in it (pub
# generic derived types make a package export its internals, which already
# changes its `.pionsig`) can hide a stale cache. Round 2: a generic one.
write_toml alt2
put "$W/xp/alt2/alt2.pion" <<'EOF'
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}

impl Show for Int {
  fn show(self : Int, sb : StringBuilder) -> Unit {
    sb.write_string(self.to_string())
  }
}

pub fn other() -> Int {
  7
}
EOF
# Distinct `.pionsig` contents naming `$2` in cache `$1` (files are keyed by
# their inputs, not their contents).
n_sigs() {
  _ns=$(for f in $(grep -l "@pion-derive-provider $2|Show=" "$1"/sig/*.pionsig 2>/dev/null); do cksum < "$f"; done | sort -u | wc -l)
  printf '%s\n' "$((_ns))"
}
# provider_swap <lib> <type> <app expression>: alias rename, then provider swap.
provider_swap() {
  lib="$1"
  write_toml "$lib" alt2
  put "$W/xp/$lib/z.pion" <<'EOF'
import "alt2"

pub fn z() -> Int {
  alt2::other()
}
EOF
  write_toml "${lib}app" "$lib"
  printf 'import "%s"\nimport "fmt"\n\npub fn main(world : World) -> Int {\n  io_println(world, %s)\n  0\n}\n' "$lib" "$3" > "$W/xp/${lib}app/src/main.pion"
  QW="$W/cas_$lib"
  e2e_seed_ccver "$QW"
  e2e_seed_ccver "$W/cas_${lib}_cold"
  OUT=$(PION_CACHE_DIR="$QW" "$PIONC" check --json "$W/xp/${lib}app" 2>&1) || fail "$lib: first check: $OUT"
  swap_line "$W/xp/$lib/a.pion" 'import "fmt"' 'import "fmt" as f2'
  OUT=$(PION_CACHE_DIR="$QW" "$PIONC" check --json "$W/xp/${lib}app" 2>&1) || fail "$lib: check after an alias rename: $OUT"
  N_RENAMED=$(n_sigs "$QW" "$2")
  swap_line "$W/xp/$lib/a.pion" 'import "fmt" as f2' 'import "alt2"'
  WARM=$(PION_CACHE_DIR="$QW" "$PIONC" check --json "$W/xp/${lib}app" 2>&1) && fail "$lib: warm check passed after the provider swap (stale cache): $WARM"
  COLD=$(PION_CACHE_DIR="$W/cas_${lib}_cold" "$PIONC" check --json "$W/xp/${lib}app" 2>&1) && fail "$lib: cold check passed after the provider swap: $COLD"
  [ "$WARM" = "$COLD" ] || fail "$lib: warm and cold check differ after the provider swap: $WARM vs $COLD"
  # The marker itself (after the behavior above): one `.pionsig` content for
  # the original and the renamed alias.
  [ "$N_RENAMED" = "1" ] || fail "$lib: .pionsig contents naming $2 after an alias rename: $N_RENAMED (want 1)"
}
put "$W/xp/qlib/a.pion" <<'EOF'
import "fmt"

#derive(Show)
pub struct Rec {
  pub v : Int
}
EOF
provider_swap qlib Rec 'fmt::show(qlib::Rec::{ v: qlib::z() })'
expect "$WARM" 'does not implement trait `fmt::Show`' "provider swap: non-generic impl"
put "$W/xp/glib/a.pion" <<'EOF'
import "fmt"

#derive(Show)
pub struct Box[T] {
  pub v : T
}
EOF
provider_swap glib Box 'glib::Box::{ v: "s" }.show_string() + glib::z().to_string()'
expect "$WARM" 'show_string' "provider swap: generic bounded method"

# --- 3) entry points ---------------------------------------------------------
P="$W/p"
printf '[package]\nname = "p"\nversion = "0.1.0"\n\n[dependencies]\njson = { std = true }\nfmt = { std = true }\n' > "$P/pion.toml"
put "$P/src/main.pion" <<'EOF'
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
OUT_NOFILE=$(printf '%s' "$OUT" | strip_json_files)
expect_not "$OUT_NOFILE" 'd__' "query defs hides generated helpers"
OUT=$("$PIONC" query analyze --json "$P")
OUT_NOFILE=$(printf '%s' "$OUT" | strip_json_files)
expect_not "$OUT_NOFILE" 'd__' "query analyze hides generated helpers"
expect_not "$OUT" '"col":10737' "query analyze has no synthesized columns"
"$PIONC" extract-lean --out "$W/lean" --json "$P" > "$W/lean.json" || fail "extract-lean"
expect "$(cat "$W/lean.json")" '"ok":true' "extract-lean ok"

# lint --fix removes a really unused import and keeps the provider import.
printf 'os = { std = true }\n' >> "$P/pion.toml"
awk '{ print } /^import "fmt"$/ { print "import \"os\"" }' "$P/src/main.pion" > "$P/src/main.pion.new"
mv "$P/src/main.pion.new" "$P/src/main.pion"
expect "$(cat "$P/src/main.pion")" 'import "os"' "unused import inserted"
"$PIONC" lint --fix --json "$P" > /dev/null || true
MAIN_TXT=$(cat "$P/src/main.pion")
expect_not "$MAIN_TXT" 'import "os"' "lint --fix removed the unused import"
expect "$MAIN_TXT" 'import "json"' "lint --fix kept the provider import"
OUT=$("$PIONC" check --json "$P")
expect "$OUT" '"ok":true' "check after lint --fix"

# Diagnostics land on the user's source.
BAD="$W/bad"
cp "$P/pion.toml" "$BAD/pion.toml"
put "$BAD/src/main.pion" <<'EOF'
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
OUT_NOFILE=$(printf '%s' "$OUT" | strip_json_files)
expect_not "$OUT_NOFILE" 'd__' "no generated name reaches --json"

# check --server: the same overlay twice, then the fixed file (expansion is idempotent).
python3 -S - "$P/src/main.pion" > "$W/srv.in" <<'EOF'
import json, sys
sys.stdout.reconfigure(encoding="utf-8", newline="\n")  # one request per LF-terminated line on every OS
good = open(sys.argv[1], encoding="utf-8", newline="").read()
bad = good.replace("port : Int", "port : Float")
for r in [{"id": 1, "files": {"src/main.pion": bad}}, {"id": 2, "files": {"src/main.pion": bad}},
          {"id": 3, "files": {"src/main.pion": good}}, {"id": 4, "files": {}}, {"id": 5, "quit": True}]:
    print(json.dumps(r))
EOF
OUT=$("$PIONC" check --server "$P" < "$W/srv.in")
[ "$(printf '%s\n' "$OUT" | grep -c 'E_DERIVE_UNSUPPORTED')" = "2" ] || fail "check --server overlays: $OUT"
line_n_into() { # <var> <text> <1-based n>
  _ln_i=0; _ln_res=""
  while IFS= read -r _ln_s || [ -n "$_ln_s" ]; do
    _ln_i=$((_ln_i + 1))
    if [ "$_ln_i" -eq "$3" ]; then _ln_res="$_ln_s"; break; fi
  done <<EOF
$2
EOF
  eval "$1=\$_ln_res"
}
line_n_into _srv_l3 "$OUT" 3
line_n_into _srv_l4 "$OUT" 4
expect "$_srv_l3" '"id":3,"ok":true' "check --server fixed overlay"
expect "$_srv_l4" '"id":4,"ok":true' "check --server baseline"
OUT_NOFILE=$(printf '%s' "$OUT" | strip_json_files)
expect_not "$OUT_NOFILE" 'E_DUP_DEF' "check --server never duplicates derived impls"

# --- 3b) table-driven type shapes x attributes (shapes/gen.py) ---------------
if command -v python3 >/dev/null 2>&1; then
  python3 -S "$E2E/shapes/gen.py" "$W/shp" || fail "shapes/gen.py"
  "$PIONC" build -o "$W/shapes.exe" "$W/shp/shapes" || fail "build the type-shape matrix"
  OUT=$(out_of "$W/shapes.exe")
  expect "$OUT" '^ok [0-9]' "type-shape matrix round trip: $OUT"
  PIONC_PY="$PIONC"
  SHP_PY="$W/shp"
  if command -v cygpath >/dev/null 2>&1; then
    PIONC_PY=$(cygpath -m "$PIONC")
    SHP_PY=$(cygpath -m "$W/shp")
  fi
  python3 -S - "$PIONC_PY" "$SHP_PY" <<'PYEOF' || fail "attribute matrix"
import json
import os
import subprocess
import sys

pionc, shp_dir = sys.argv[1], sys.argv[2]
with open(os.path.join(shp_dir, "attrs.tsv"), "r", encoding="utf-8") as f:
    cases = [tuple(line.split("\t", 1)) for line in f.read().splitlines() if line]
if not cases:
    sys.stderr.write("FAIL: std/json e2e: attrs.tsv is empty\n")
    sys.exit(1)

# All attr packages share the same pion.toml dependencies (json, fmt): feed all
# cases as overlays into one `pionc check --server` session (39 -> 1 process).
host_pkg = os.path.join(shp_dir, "attrs", cases[0][0])
reqs = []
for i, (c, _) in enumerate(cases, 1):
    src_path = os.path.join(shp_dir, "attrs", c, "src", "main.pion")
    with open(src_path, "r", encoding="utf-8") as sf:
        src = sf.read()
    reqs.append(json.dumps({"id": i, "files": {"src/main.pion": src}}))
reqs.append(json.dumps({"id": len(cases) + 1, "quit": True}))
r = subprocess.run(
    [pionc, "check", "--server", host_pkg],
    input="\n".join(reqs) + "\n",
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    encoding="utf-8",
    errors="replace",
)
by_id = {}
for line in r.stdout.splitlines():
    line = line.strip()
    if line.startswith("{"):
        doc = json.loads(line)
        if "id" in doc:
            by_id[doc["id"]] = line
for i, (c, want) in enumerate(cases, 1):
    out = by_id.get(i)
    if out is None:
        sys.stderr.write(f"FAIL: std/json e2e: attribute case {c}: missing server response (rc={r.returncode}, stderr={r.stderr})\n")
        sys.exit(1)
    needle = '"ok":true' if want == "ok" else f'"code":"{want}"'
    if needle not in out:
        sys.stderr.write(f"FAIL: std/json e2e: attribute case {c}: expected '{needle}' in: {out}\n")
        sys.exit(1)
if len(cases) + 1 not in by_id or r.returncode != 0:
    sys.stderr.write(f"FAIL: std/json e2e: attribute server exit rc={r.returncode}, stderr={r.stderr}\n")
    sys.exit(1)
PYEOF
  python3 -S - "$W/unbox_reg" <<'PYEOF' || fail "generate unbox_reg"
import json, os, sys

out = sys.argv[1]
os.makedirs(os.path.join(out, "src"), exist_ok=True)
with open(os.path.join(out, "pion.toml"), "w", encoding="utf-8", newline="\n") as f:
    f.write('[package]\nname = "unbox_reg"\nversion = "0.1.0"\n\n[dependencies]\njson = { std = true }\n')

s64_fields = "\n".join(f"  f{i} : Int" for i in range(64))
s64_inits = ", ".join(f"f{i}: {i}" for i in range(64))
s64_no63 = ",".join(f'\\"f{i}\\":{i}' for i in range(63))
s64_dup63 = s64_no63 + ',\\"f63\\":63,\\"f63\\":64'

s65_inits = s64_inits + ', ignored: Option::None, f64: Some("last")'
s65_prefix = s64_no63 + ',\\"f63\\":63'
long_key = "x" * 16384
escaped_key = 'a"b\\c'
escaped_text = json.dumps({escaped_key: 42}, separators=(",", ":"))

src = f'''import "json"

// Generated names must not pick up this constant or the type parameters.
let None : Int = 7

#derive(Json)
struct Count {{ n : Int }}

// A generated constructor must not call a package closure of the same name.
let Err : (json::DecodeError) -> Result[Count, json::DecodeError] = fn(_) {{ Result::Ok(Count::{{ n: 7 }}) }}
let Ok : (Count) -> Result[Count, json::DecodeError] = fn(_) {{ Result::Ok(Count::{{ n: 8 }}) }}

#derive(Json)
struct Bag[UInt64] {{ v : UInt64 }}

#derive(Json)
struct S[Option] {{ n : Int }}

#derive(Json)
struct Empty {{}}

#derive(Json)
struct Skipped {{
  #json(skip, default = 9)
  x : Int
}}

#thread_local
let CALLS : Array[Int] = []

fn record(n : Int) -> Int {{
  CALLS.push(n)
  n
}}

#derive(Json)
struct Effects {{
  first : Int
  #json(default = record(1))
  a : Int
  #json(skip, default = record(2))
  b : Int
  last : Int
  #json(default = record(3))
  c : Int
}}

#derive(Json)
pub struct OrderArrFirst {{
  tags : Array[String]
  n : Int
  id : Int64
  name : String
  score : Double
  ok : Bool
  note : Option[String]
}}

#derive(Json)
pub struct OrderPrimFirst {{
  id : Int64
  tags : Array[String]
  name : String
  score : Double
  ok : Bool
  note : Option[String]
}}

#derive(Json)
pub struct AllTypes {{
  a : Int
  b : Int64
  c : UInt
  d : UInt64
  e : Double
  f : Bool
  g : String
  h : Option[String]
  k : Array[String]
}}

#derive(Json)
pub struct WithDefaults {{
  #json(default = 7)
  a : Int
  #json(default = 8L)
  b : Int64
  #json(default = 9U)
  c : UInt
  #json(default = 10UL)
  d : UInt64
  #json(default = 1.5)
  e : Double
  #json(default = true)
  f : Bool
  #json(default = "def")
  g : String
  #json(default = Some("opt"))
  h : Option[String]
  req : Int
}}

#derive(Json)
pub struct WithSkip {{
  #json(skip, default = 42)
  sk_i : Int
  a : Int
  #json(skip)
  sk_opt : Option[String]
  b : String
}}

#derive(Json)
pub struct S64 {{
{s64_fields}
}}

#derive(Json)
pub struct S65 {{
  #json(skip)
  ignored : Option[String]
{s64_fields}
  #json(default = Some("missing"))
  f64 : Option[String]
}}

#derive(Json)
struct S66 {{
{s64_fields}
  f64 : Int
  child : Count
}}

#derive(Json)
pub struct Parent {{
  #json(rename = "名")
  child : Option[WithSkip]
  id : Int
}}

#derive(Json)
pub struct TabKey {{
  #json(rename = "x\\ty")
  value : Int
}}

#derive(Json)
struct EscapedKey {{
  #json(rename = {json.dumps(escaped_key)})
  value : Int
}}

#derive(Json)
struct MaxKey {{
  #json(rename = "{long_key[:-1]}")
  value : Int
}}

#derive(Json)
pub struct LongKey {{
  #json(rename = "{long_key}")
  value : Int
}}

fn check_missing[T](res : Result[T, json::DecodeError], key : String, label : String) -> Unit {{
  match res {{
    Ok(_) => panic("expected missing " + key + " in " + label)
    Err(e) =>
      if !(e.kind is Missing) || e.reason != "missing key `" + key + "`" {{
        panic(label + ": got " + e.to_string())
      }}
  }}
}}

fn check_dup[T](res : Result[T, json::DecodeError], key : String, label : String) -> Unit {{
  match res {{
    Ok(_) => panic("expected dup " + key + " in " + label)
    Err(e) =>
      if !(e.kind is Duplicate) || e.reason != "duplicate key `" + key + "`" {{
        panic(label + ": got " + e.to_string())
      }}
  }}
}}

pub fn main(world : World) -> Int {{
  // 1) Missing-key declaration order (container before prim, prim before container)
  let m1 : Result[OrderArrFirst, json::DecodeError] = json::from_str("{{}}")
  check_missing(m1, "tags", "arr-first empty")
  let m2 : Result[OrderArrFirst, json::DecodeError] = json::from_str("{{\\"tags\\":[]}}")
  check_missing(m2, "n", "arr-first tags-only")
  let m3 : Result[OrderArrFirst, json::DecodeError] = json::from_str("{{\\"n\\":1,\\"id\\":2,\\"name\\":\\"x\\",\\"score\\":1.5,\\"ok\\":true}}")
  check_missing(m3, "tags", "arr-first missing tags")
  let m4 : Result[OrderPrimFirst, json::DecodeError] = json::from_str("{{}}")
  check_missing(m4, "id", "prim-first empty")
  let m5 : Result[OrderPrimFirst, json::DecodeError] = json::from_str("{{\\"id\\":1,\\"name\\":\\"a\\",\\"score\\":0.5,\\"ok\\":false}}")
  check_missing(m5, "tags", "prim-first missing tags")

  // 2) Duplicate keys across all unboxed primitives, String, Option, Array
  let base = "\\"a\\":1,\\"b\\":2,\\"c\\":3,\\"d\\":4,\\"e\\":1.5,\\"f\\":true,\\"g\\":\\"s\\",\\"h\\":\\"o\\",\\"k\\":[]"
  let dup_cases : Array[(String, String)] = [
    ("a", "{{" + base + ",\\"a\\":2}}"),
    ("b", "{{" + base + ",\\"b\\":3}}"),
    ("c", "{{" + base + ",\\"c\\":4}}"),
    ("d", "{{" + base + ",\\"d\\":5}}"),
    ("e", "{{" + base + ",\\"e\\":2.5}}"),
    ("f", "{{" + base + ",\\"f\\":false}}"),
    ("g", "{{" + base + ",\\"g\\":\\"t\\"}}"),
    ("h", "{{" + base + ",\\"h\\":null}}"),
    ("h", "{{\\"a\\":1,\\"b\\":2,\\"c\\":3,\\"d\\":4,\\"e\\":1.5,\\"f\\":true,\\"g\\":\\"s\\",\\"h\\":null,\\"h\\":\\"x\\",\\"k\\":[]}}"),
    ("k", "{{" + base + ",\\"k\\":[]}}"),
  ]
  for pair in dup_cases {{
    let r : Result[AllTypes, json::DecodeError] = json::from_str(pair.1)
    check_dup(r, pair.0, "dup " + pair.0)
  }}

  // 3) #json(default = ...) vs explicit zero / empty / false / null
  let d1 : Result[WithDefaults, json::DecodeError] = json::from_str("{{\\"req\\":1}}")
  match d1 {{
    Ok(v) => {{
      if v.a != 7 || v.b != 8L || v.c != 9U || v.d != 10UL || v.e != 1.5 || !v.f || v.g != "def" || v.req != 1 {{
        panic("defaults mismatch")
      }}
      match v.h {{
        Some(s) => if s != "opt" {{ panic("default opt value") }}
        None => panic("default opt None")
      }}
    }}
    Err(e) => panic("d1 err: " + e.to_string())
  }}
  let d2 : Result[WithDefaults, json::DecodeError] = json::from_str(
    "{{\\"a\\":0,\\"b\\":0,\\"c\\":0,\\"d\\":0,\\"e\\":0.0,\\"f\\":false,\\"g\\":\\"\\",\\"h\\":null,\\"req\\":0}}",
  )
  match d2 {{
    Ok(v) => {{
      if v.a != 0 || v.b != 0L || v.c != 0U || v.d != 0UL || v.e != 0.0 || v.f || v.g != "" || v.req != 0 {{
        panic("explicit zero overwritten by default")
      }}
      if !(v.h is None) {{
        panic("explicit null overwritten by default")
      }}
    }}
    Err(e) => panic("d2 err: " + e.to_string())
  }}
  let d3 : Result[WithDefaults, json::DecodeError] = json::from_str("{{}}")
  check_missing(d3, "req", "defaults missing req")

  // 4) #json(skip) mixed with unboxed fields
  let sk1 : Result[WithSkip, json::DecodeError] = json::from_str(
    "{{\\"a\\":3,\\"b\\":\\"hi\\",\\"sk_i\\":999,\\"sk_opt\\":\\"nope\\"}}",
  )
  match sk1 {{
    Ok(v) => {{
      if v.sk_i != 42 || v.a != 3 || !(v.sk_opt is None) || v.b != "hi" {{
        panic("skip mismatch")
      }}
    }}
    Err(e) => panic("sk1 err: " + e.to_string())
  }}
  let sk2 : Result[WithSkip, json::DecodeError] = json::from_str("{{\\"a\\":3}}")
  check_missing(sk2, "b", "skip missing b")
  let sk3 : Result[WithSkip, json::DecodeError] = json::from_str("{{\\"a\\":3,\\"a\\":4,\\"b\\":\\"hi\\"}}")
  check_dup(sk3, "a", "skip dup a")

  // 5a) 64-field boundary (bit 63 = 1UL << 63)
  let v64 = S64::{{ {s64_inits} }}
  let t64 = json::to_string(v64)
  let r64 : Result[S64, json::DecodeError] = json::from_str(t64)
  match r64 {{
    Ok(w) => if w.f0 != 0 || w.f63 != 63 || json::to_string(w) != t64 {{ panic("s64 roundtrip") }}
    Err(e) => panic("s64 err: " + e.to_string())
  }}
  let m64 : Result[S64, json::DecodeError] = json::from_str("{{{s64_no63}}}")
  check_missing(m64, "f63", "s64 missing f63")
  let p64 : Result[S64, json::DecodeError] = json::from_str("{{{s64_dup63}}}")
  check_dup(p64, "f63", "s64 dup f63")

  // 5b) The 65th wire field needs a new mask. Skipped fields take no bits.
  let v65 = S65::{{ {s65_inits} }}
  let t65 = json::to_string(v65)
  let r65 : Result[S65, json::DecodeError] = json::from_str(t65)
  match r65 {{
    Ok(w) => if w.f0 != 0 || w.f63 != 63 || json::to_string(w) != t65 {{ panic("s65 roundtrip") }}
    Err(e) => panic("s65 err: " + e.to_string())
  }}
  let m65 : Result[S65, json::DecodeError] = json::from_str("{{{s64_no63}}}")
  check_missing(m65, "f63", "s65 missing f63")
  let p65 : Result[S65, json::DecodeError] = json::from_str("{{{s65_prefix},\\"f64\\":\\"a\\",\\"f64\\":\\"b\\"}}")
  check_dup(p65, "f64", "s65 dup f64")
  let dup_null : Result[S65, json::DecodeError] = json::from_str("{{{s65_prefix},\\"f64\\":null,\\"f64\\":\\"b\\"}}")
  check_dup(dup_null, "f64", "s65 dup after null")
  let absent : Result[S65, json::DecodeError] = json::from_str("{{{s65_prefix}}}")
  match absent {{
    Ok(w) => if w.f64.unwrap_or("") != "missing" {{ panic("s65 default") }}
    Err(e) => panic(e.to_string())
  }}
  let explicit : Result[S65, json::DecodeError] = json::from_str("{{\\"f64\\":null,{s65_prefix}}}")
  match explicit {{
    Ok(w) => if !(w.f64 is None) {{ panic("s65 explicit null") }}
    Err(e) => panic(e.to_string())
  }}

  // 5c) Both scalar and boxed fields past bit 63 are required.
  let missing64 : Result[S66, json::DecodeError] = json::from_str("{{{s65_prefix}}}")
  check_missing(missing64, "f64", "s66 scalar")
  let missing65 : Result[S66, json::DecodeError] = json::from_str("{{{s65_prefix},\\"f64\\":64}}")
  check_missing(missing65, "child", "s66 boxed")
  let dup65 : Result[S66, json::DecodeError] = json::from_str("{{\\"child\\":{{\\"n\\":7}},\\"child\\":null}}")
  check_dup(dup65, "child", "s66 boxed")
  let t66 = "{{{s65_prefix},\\"f64\\":64,\\"child\\":{{\\"n\\":7}}}}"
  let r66 : Result[S66, json::DecodeError] = json::from_str(t66)
  match r66 {{
    Ok(w) => if w.child.n != 7 || json::to_string(w) != t66 {{ panic("s66 roundtrip") }}
    Err(e) => panic(e.to_string())
  }}

  // 6) Wrap to an escaped, renamed key after skipping an unknown object.
  // The optional child's error must retain its parent's key.
  let nested : Result[Parent, json::DecodeError] = json::from_str(
    "{{\\"id\\":1,\\"extra\\":{{\\"id\\":2}},\\"\\\\u540d\\":{{\\"b\\":\\"ok\\",\\"a\\":false}}}}",
  )
  match nested {{
    Ok(_) => panic("invalid child")
    Err(e) => if !(e.kind is Type) || e.path() != "$[\\"名\\"].a" {{ panic(e.to_string()) }}
  }}

  // 7) Both sides of the two-byte length limit are legal JSON.
  let limit : Result[MaxKey, json::DecodeError] = json::from_str(json::to_string(MaxKey::{{ value: 42 }}))
  match limit {{
    Ok(w) => if w.value != 42 {{ panic("max key") }}
    Err(e) => panic(e.to_string())
  }}
  let long : Result[LongKey, json::DecodeError] = json::from_str(json::to_string(LongKey::{{ value: 42 }}))
  match long {{
    Ok(w) => if w.value != 42 {{ panic("long key") }}
    Err(e) => panic(e.to_string())
  }}

  // 8) Speculative matching must leave malformed input for the parser.
  for bad in ["{{\\"a\\":1\\"b\\":\\"s\\"}}", "{{\\"a\\":1,\\"b", "{{\\"a\\":1,\\"b\\""] {{
    let invalid : Result[WithSkip, json::DecodeError] = json::from_str(bad)
    match invalid {{
      Ok(_) => panic("accepted " + bad)
      Err(e) => if !(e.kind is Syntax) {{ panic(e.to_string()) }}
    }}
  }}
  let raw : Result[TabKey, json::DecodeError] = json::from_str("{{\\"x\\ty\\":2}}")
  match raw {{
    Ok(_) => panic("raw tab in key")
    Err(e) => if !(e.kind is Syntax) {{ panic(e.to_string()) }}
  }}
  let escaped : Result[TabKey, json::DecodeError] = json::from_str("{{\\"x\\\\ty\\":2}}")
  match escaped {{
    Ok(v) => if v.value != 2 {{ panic("escaped tab in key") }}
    Err(e) => panic(e.to_string())
  }}
  let quoted : Result[EscapedKey, json::DecodeError] = json::from_str({json.dumps(escaped_text)})
  match quoted {{
    Ok(v) => if v.value != 42 || json::to_string(v) != {json.dumps(escaped_text)} {{ panic("quote and backslash") }}
    Err(e) => panic(e.to_string())
  }}

  // After an escaped key, an ordinary key must replace the decoded one.
  let wrong : Result[WithSkip, json::DecodeError] = json::from_str("{{\\"\\\\u0061\\":1,\\"b\\":false}}")
  match wrong {{
    Ok(_) => panic("invalid b")
    Err(e) => if !(e.kind is Type) || e.path() != "$.b" {{ panic(e.to_string()) }}
  }}

  // 9) A missing field stops default evaluation at its declaration.
  let early : Result[Effects, json::DecodeError] = json::from_str("{{}}")
  check_missing(early, "first", "early")
  if CALLS.length() != 0 {{ panic("premature default") }}
  let late : Result[Effects, json::DecodeError] = json::from_str("{{\\"first\\":0}}")
  check_missing(late, "last", "late")
  if CALLS.length() != 2 || CALLS[0] != 1 || CALLS[1] != 2 {{ panic("default order") }}
  CALLS.clear()
  let effects : Result[Effects, json::DecodeError] = json::from_str("{{\\"first\\":0,\\"a\\":4,\\"last\\":0}}")
  match effects {{
    Ok(v) => if v.a != 4 || CALLS.length() != 2 || CALLS[0] != 2 || CALLS[1] != 3 {{ panic("present field default") }}
    Err(e) => panic(e.to_string())
  }}

  // 10) No wire fields, shadowed names and generic entry points.
  let empty : Result[Empty, json::DecodeError] = json::from_str("{{\\"x\\":[1]}}")
  match empty {{
    Ok(v) => if json::to_string(v) != "{{}}" {{ panic("empty struct") }}
    Err(e) => panic(e.to_string())
  }}
  let skipped : Result[Skipped, json::DecodeError] = json::from_str("{{\\"x\\":[1]}}")
  match skipped {{
    Ok(v) => if v.x != 9 || json::to_string(v) != "{{}}" {{ panic("all skipped") }}
    Err(e) => panic(e.to_string())
  }}
  let truncated : Result[Count, json::DecodeError] = json::from_str("{{")
  match truncated {{
    Ok(_) => panic("shadowed Err")
    Err(e) => if !(e.kind is Syntax) {{ panic(e.to_string()) }}
  }}
  let count : Result[Count, json::DecodeError] = json::from_str("{{\\"n\\":7}}")
  match count {{
    Ok(v) => if v.n != None {{ panic("shadowed Ok or None") }}
    Err(e) => panic(e.to_string())
  }}
  let bag : Result[Bag[String], json::DecodeError] = Bag::from_json_str("{{\\"v\\":\\"abc\\"}}")
  match bag {{
    Ok(v) => if v.v != "abc" || v.to_json_string() != "{{\\"v\\":\\"abc\\"}}" {{ panic("shadowed UInt64") }}
    Err(e) => panic(e.to_string())
  }}
  let s : Result[S[String], json::DecodeError] = S::from_json_str("{{\\"n\\":7}}")
  match s {{
    Ok(v) => if v.n != 7 || v.to_json_string() != "{{\\"n\\":7}}" {{ panic("shadowed Option") }}
    Err(e) => panic(e.to_string())
  }}

  io_println(world, "unbox_reg ok")
  0
}}
'''
with open(os.path.join(out, "src", "main.pion"), "w", encoding="utf-8", newline="\n") as f:
    f.write(src)
PYEOF
  "$PIONC" build -o "$W/unbox_reg.exe" "$W/unbox_reg" || fail "build unbox_reg"
  # A silent fallback to the original Reader API would also pass the round trips.
  if command -v nm >/dev/null 2>&1; then
    nm "$W/unbox_reg.exe" > "$W/unbox_reg.nm"
    for method in next_derived_key read_derived_field read_derived_option; do
      grep -q "Reader__$method" "$W/unbox_reg.nm" || fail "missing std/json Reader::$method"
    done
  fi
  [ "$(out_of "$W/unbox_reg.exe")" = "unbox_reg ok" ] || fail "run unbox_reg"
  if command -v node >/dev/null 2>&1; then
    "$PIONC" build --target wasm32 -o "$W/unbox_reg.wasm" "$W/unbox_reg" || fail "build unbox_reg wasm32"
    [ "$(out_of node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/unbox_reg.wasm")" = "unbox_reg ok" ] || fail "run unbox_reg wasm32"
  fi
else
  echo "NOTE: std/json e2e: python3 not found; skipping the type-shape / attribute matrix"
fi

# --- 3b) #derive(Json) via from_tree (native and wasm32) ----------------------
mkdir -p "$W/ft_e2e/src"
put "$W/ft_e2e/pion.toml" <<'EOF'
[package]
name = "ft_e2e"
version = "0.1.0"

[dependencies]
json = { std = true }
EOF
put "$W/ft_e2e/src/main.pion" <<'EOF'
import "json"

fn ft_check(cond : Bool, msg : String) -> Unit {
  if !cond {
    panic(msg)
  }
}

fn ft_parse(s : String) -> json::JsonValue {
  match json::parse(s) {
    Ok(v) => v
    Err(e) => panic("parse failed: " + e)
  }
}

fn ft_same_err(label : String, got : json::DecodeError, want : json::DecodeError) -> Unit {
  ft_check(
    got.kind == want.kind && got.path() == want.path() && got.reason == want.reason,
    label + ": got (" + got.to_string() + "), want (" + want.to_string() + ")",
  )
}

#derive(Json)
#json(rename_all = "camelCase")
pub struct Inner {
  pub item_id : Int
  pub label : String
}

#derive(Json)
#json(rename_all = "snake_case")
pub struct Profile {
  pub display_name : String
  #json(default = 7)
  pub retry_count : Int
  #json(skip, default = "kept")
  pub note : String
  pub opt_tag : Option[String]
  pub scores : Array[Double]
  pub flags : ImmArray[Bool]
  pub meta : Map[String, Int]
  pub pair : (String, Int)
  pub inner : Inner
  pub extra : json::JsonValue
}

#derive(Json)
pub enum UnitE {
  Alpha
  Beta
}

#derive(Json)
pub enum ExtE {
  Ping
  Count(Int)
  Pair(String, Bool)
}

#derive(Json)
#json(tag = "kind", rename_all = "snake_case")
pub enum IntE {
  Idle
  Loaded(Inner)
}

#derive(Json)
#json(tag = "t", content = "c", rename_all = "snake_case")
pub enum AdjE {
  Empty
  Num(Int64)
  Detail(Inner)
}

enum Slot {
  Gap
  Entry(String, RNode)
}

enum RNode {
  RNull
  RNum(String)
  RStr(String)
  RArr(Array[RNode])
  RObj(Array[Slot])
}

impl json::JsonTree for RNode {
  fn kind(self : RNode) -> json::ValueKind {
    match self {
      RNull => json::ValueKind::Null
      RNum(_) => json::ValueKind::Number
      RStr(_) => json::ValueKind::String
      RArr(_) => json::ValueKind::Array
      RObj(_) => json::ValueKind::Object
    }
  }
  fn places(self : RNode) -> Int {
    match self {
      RObj(xs) => xs.length()
      RArr(xs) => xs.length()
      _ => 0
    }
  }
  fn has_place(self : RNode, i : Int) -> Bool {
    match self {
      RObj(xs) => i >= 0 && i < xs.length() && (xs[i] is Entry(_, _))
      _ => false
    }
  }
  fn key_at(self : RNode, i : Int) -> String {
    match self {
      RObj(xs) =>
      match xs[i] {
        Entry(k, _) => k
        Gap => ""
      }
      _ => ""
    }
  }
  fn node_at(self : RNode, i : Int) -> RNode {
    match self {
      RObj(xs) =>
      match xs[i] {
        Entry(_, v) => v
        Gap => RNull
      }
      RArr(xs) => xs[i]
      _ => RNull
    }
  }
  fn as_str(self : RNode) -> String {
    match self {
      RStr(s) => s
      _ => ""
    }
  }
  fn as_bool(self : RNode) -> Bool {
    false
  }
  fn as_int64(self : RNode) -> Option[Int64] {
    None
  }
  fn as_double(self : RNode) -> Option[Double] {
    None
  }
  fn as_number_raw(self : RNode) -> Option[String] {
    match self {
      RNum(s) => Some(s)
      _ => None
    }
  }
}

pub fn main(world : World) -> Int {
  let doc = "{\"display_name\":\"Lin\",\"opt_tag\":\"vip\",\"scores\":[1.5,-2.0],\"flags\":[true,false],\"meta\":{\"a\":1,\"b\":2},\"pair\":[\"hi\",9],\"inner\":{\"itemId\":42,\"label\":\"ok\"},\"extra\":{\"x\":[1,null,true,2.5,\"s\"]},\"unknown\":[1,2]}"
  let ps : Result[Profile, json::DecodeError] = json::from_str(doc)
  let pt : Result[Profile, json::DecodeError] = json::from_tree(ft_parse(doc))
  match (ps, pt) {
    (Ok(a), Ok(b)) => ft_check(json::to_string(a) == json::to_string(b) && b.note == "kept" && b.retry_count == 7, "profile")
    _ => panic("profile decode failed")
  }
  let bad_docs = [
    "{\"display_name\":\"a\",\"opt_tag\":null,\"scores\":[1.0,\"x\"],\"flags\":[],\"meta\":{},\"pair\":[\"a\",1],\"inner\":{\"itemId\":1,\"label\":\"l\"},\"extra\":null}",
    "{\"display_name\":\"a\",\"opt_tag\":null,\"scores\":[],\"flags\":[],\"meta\":{\"k v\":\"x\"},\"pair\":[\"a\",1],\"inner\":{\"itemId\":1,\"label\":\"l\"},\"extra\":null}",
    "{\"display_name\":\"a\",\"opt_tag\":null,\"scores\":[],\"flags\":[],\"meta\":{\"k\":1,\"k\":2},\"pair\":[\"a\",1],\"inner\":{\"itemId\":1,\"label\":\"l\"},\"extra\":null}",
    "{\"display_name\":\"a\",\"opt_tag\":null,\"scores\":[],\"flags\":[],\"meta\":{},\"pair\":[\"a\",1],\"inner\":{\"itemId\":1},\"extra\":null}",
    "{\"display_name\":\"a\",\"opt_tag\":null,\"scores\":[],\"flags\":[],\"meta\":{},\"pair\":[\"a\",9999999999999],\"inner\":{\"itemId\":1,\"label\":\"l\"},\"extra\":null}",
    "{\"display_name\":\"a\",\"opt_tag\":null,\"scores\":[],\"flags\":[],\"meta\":{},\"pair\":[\"a\",1],\"inner\":{\"itemId\":1,\"label\":\"l\"},\"extra\":null,\"display_name\":\"b\"}",
  ]
  for d in bad_docs {
    let rs : Result[Profile, json::DecodeError] = json::from_str(d)
    let rt : Result[Profile, json::DecodeError] = json::from_tree(ft_parse(d))
    match (rs, rt) {
      (Err(es), Err(et)) => ft_same_err("profile err " + d, et, es)
      _ => panic("profile err mismatch")
    }
  }
  for s in ["\"Alpha\"", "\"Gamma\"", "1"] {
    let rs : Result[UnitE, json::DecodeError] = json::from_str(s)
    let rt : Result[UnitE, json::DecodeError] = json::from_tree(ft_parse(s))
    match (rs, rt) {
      (Ok(a), Ok(b)) => ft_check(json::to_string(a) == json::to_string(b), "unit ok")
      (Err(es), Err(et)) => ft_same_err("unit " + s, et, es)
      _ => panic("unit mismatch")
    }
  }
  for s in ["\"Ping\"", "{\"Count\":5}", "{\"Pair\":[\"x\",true]}", "{}", "{\"Count\":1,\"z\":2}", "{\"Bad\":1}"] {
    let rs : Result[ExtE, json::DecodeError] = json::from_str(s)
    let rt : Result[ExtE, json::DecodeError] = json::from_tree(ft_parse(s))
    match (rs, rt) {
      (Ok(a), Ok(b)) => ft_check(json::to_string(a) == json::to_string(b), "ext ok")
      (Err(es), Err(et)) => ft_same_err("ext " + s, et, es)
      _ => panic("ext mismatch")
    }
  }
  for s in ["{\"kind\":\"idle\"}", "{\"itemId\":3,\"kind\":\"loaded\",\"label\":\"z\"}", "{\"label\":\"z\"}", "{\"kind\":1}", "{\"kind\":\"idle\",\"kind\":\"idle\"}", "{\"kind\":\"ghost\"}"] {
    let rs : Result[IntE, json::DecodeError] = json::from_str(s)
    let rt : Result[IntE, json::DecodeError] = json::from_tree(ft_parse(s))
    match (rs, rt) {
      (Ok(a), Ok(b)) => ft_check(json::to_string(a) == json::to_string(b), "int ok")
      (Err(es), Err(et)) => ft_same_err("int " + s, et, es)
      _ => panic("int mismatch")
    }
  }
  for s in ["{\"t\":\"empty\"}", "{\"c\":null,\"t\":\"empty\"}", "{\"c\":99,\"t\":\"num\"}", "{\"t\":\"detail\",\"c\":{\"itemId\":7,\"label\":\"d\"}}", "{\"t\":\"num\"}", "{\"t\":\"num\",\"c\":1,\"c\":2}", "{\"t\":\"bad\",\"c\":1}"] {
    let rs : Result[AdjE, json::DecodeError] = json::from_str(s)
    let rt : Result[AdjE, json::DecodeError] = json::from_tree(ft_parse(s))
    match (rs, rt) {
      (Ok(a), Ok(b)) => ft_check(json::to_string(a) == json::to_string(b), "adj ok")
      (Err(es), Err(et)) => ft_same_err("adj " + s, et, es)
      _ => panic("adj mismatch")
    }
  }
  // Gapped RawTree into #derive(Json) struct and internally tagged enum.
  let gapped = RNode::RObj([
    Slot::Gap,
    Slot::Entry("itemId", RNode::RNum("9")),
    Slot::Gap,
    Slot::Entry("kind", RNode::RStr("loaded")),
    Slot::Entry("label", RNode::RStr("g")),
  ])
  let ge : Result[IntE, json::DecodeError] = json::from_tree(gapped)
  ft_check(ge is Ok(v) && json::to_string(v) == "{\"kind\":\"loaded\",\"itemId\":9,\"label\":\"g\"}", "gapped IntE")
  let bad_num = RNode::RObj([Slot::Entry("itemId", RNode::RNum("1.0")), Slot::Entry("label", RNode::RStr("x"))])
  let bn : Result[Inner, json::DecodeError] = json::from_tree(bad_num)
  ft_check(bn is Err(e) && e.kind == json::DecodeErrorKind::Type && e.path() == "$.itemId" && e.reason == "expected integer (Int), found number `1.0`", "bad num path")
  let u_deep = json::from_tree_with_depth(ft_parse("{\"itemId\":1,\"label\":\"x\",\"extra\":[[[1]]]}"), 3)
  let _ : Result[Inner, json::DecodeError] = u_deep
  ft_check(u_deep is Err(e) && e.kind == json::DecodeErrorKind::Depth, "depth")
  io_println(world, "from_tree ok")
  0
}
EOF
"$PIONC" build -o "$W/ft_e2e.exe" "$W/ft_e2e" || fail "build ft_e2e"
[ "$(out_of "$W/ft_e2e.exe")" = "from_tree ok" ] || fail "run ft_e2e"
if command -v node >/dev/null 2>&1; then
  "$PIONC" build --target wasm32 -o "$W/ft_e2e.wasm" "$W/ft_e2e" || fail "build ft_e2e wasm32"
  [ "$(out_of node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$W/ft_e2e.wasm")" = "from_tree ok" ] || fail "run ft_e2e wasm32"
fi

# --- 4) code size budget: started before section 1, joined here ---------------
if [ -n "$SIZE_PID" ]; then
  rc=0; wait "$SIZE_PID" || rc=$?
  SIZE_PID=""
  cat "$W/size.log"
  [ "$rc" -eq 0 ] || fail "std/json code size budget (step 4, output above)"
fi

echo "std/json e2e: ok"
