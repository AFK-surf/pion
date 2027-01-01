#!/bin/sh
# Standard library that ships with the toolchain: `{ std = true }` dependencies
# (SPEC §6) resolve offline from `$PION_SRC/std`, `<pionc>/../share/pion/std`
# or `<pionc>/../std`, with `source_id = std|<name>`, no `pion.lock` entry,
# content-hashed caches, stable diagnostics, `pionc add --std`, `doctor`, the
# `W_STD_DUPLICATE` warning and the `pionc init --template cli` skeleton.
set -eu
. "$(dirname -- "$0")/../lib.sh"

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd -P)"
PIONC="${1:-$ROOT_DIR/out/pionc2}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd -P)/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'chmod -R u+w "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT
unset PION_SRC PION_REGISTRY || true
export PION_CACHE_DIR="$TMP_DIR/cas"
e2e_seed_ccver "$PION_CACHE_DIR"
export PION_GIT_CACHE_DIR="$TMP_DIR/git"

fail() { echo "FAIL (std_bundled): $*" >&2; exit 1; }
expect() {
  printf '%s' "$1" | grep -q -- "$2" || fail "$3: expected '$2' in: $1"
}
expect_not() {
  if printf '%s' "$1" | grep -q -- "$2"; then fail "$3: unexpected '$2' in: $1"; fi
}
# cas_counts <diag.json> -> "hit miss" of the native package objects.
cas_counts() {
  python3 -S -c 'import json, sys; c = json.load(open(sys.argv[1]))["cas"]; print(c["hit"], c["miss"])' "$1"
}
# run_cli <args...>: stdout, stderr and exit code into $W/c.out, c.err, c.rc.
run_cli() {
  set +e
  "$B" "$@" > "$W/c.out" 2> "$W/c.err"
  echo $? > "$W/c.rc"
  set -e
}
G="git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c init.defaultBranch=main"

# std/tls builds everywhere without OpenSSL headers (Linux loads libssl at run time).
HAVE_TLS=1

core_and_diag_cases() {
W="$TMP_DIR/part_a"
mkdir -p "$W"
export PION_GIT_CACHE_DIR="$W/git"
ORIG_CACHE_DIR="$PION_CACHE_DIR"

# --- 1) os + proc from the out/ layout, offline, fresh cache, no pion.lock ----
APP="$W/app"
mkdir -p "$APP/src"
cat > "$APP/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
os = { std = true }
proc = { std = true }
EOF
cat > "$APP/src/main.pion" <<'EOF'
import "os"
import "proc"

pub fn main(world : World) -> Int {
  let st = proc::exec_inherit(world, ["sh", "-c", "exit 3"], proc::spawn_options())
  let code = match st {
    Ok(proc::ExitStatus::Exited(c)) => c
    _ => -1
  }
  io_println(world, "pid_ok=" + (os::pid(world) > 0).to_string() + " child=" + code.to_string())
  0
}
EOF
"$PIONC" build --offline -o "$W/app_bin" "$APP"
OUT="$("$W/app_bin")"
[ "$OUT" = "pid_ok=true child=3" ] || fail "std os+proc app printed '$OUT'"
[ ! -e "$APP/pion.lock" ] || fail "std-only graph must not write pion.lock"
"$PIONC" build --locked --offline -o "$W/app_bin2" "$APP"
FETCH="$("$PIONC" fetch --json "$APP")"
expect "$FETCH" '"name":"os","canon_id":"os__' "fetch lists std os"
expect "$FETCH" '"source":"std"' "fetch source std"
expect "$FETCH" '"lock":""' "fetch writes no lock for std deps"
expect "$FETCH" "\"dir\":\"$ROOT_DIR/std/os\"" "out/ layout resolves <pionc>/../std"
TEST_JSON="$("$PIONC" test --json "$APP")"
expect "$TEST_JSON" '"packages":\["app"\]' "pionc test never selects std packages"
echo "std_bundled 1) offline std os+proc build, no pion.lock: OK"

# --- 2) git dep + std deps: pion.lock reproducible, byte-stable, std-free -----
LIB_REPO="$W/repos/util"
mkdir -p "$LIB_REPO/src"
# A git package may itself depend on the standard library.
printf '[package]\nname = "util"\nversion = "0.1.0"\n\n[dependencies]\nregex = { std = true }\n' > "$LIB_REPO/pion.toml"
printf 'import "regex"\n\npub fn quote(s : String) -> String {\n  regex::escape(s)\n}\n' > "$LIB_REPO/src/lib.pion"
(cd "$LIB_REPO" && $G init -q && $G add -A && $G commit -q -m util)
cat >> "$APP/pion.toml" <<EOF
util = { git = "file://$LIB_REPO" }
EOF
"$PIONC" fetch --json "$APP" > /dev/null
[ -f "$APP/pion.lock" ] || fail "git dep must write pion.lock"
cp "$APP/pion.lock" "$W/lock1"
expect_not "$(cat "$APP/pion.lock")" "std" "pion.lock never records std deps"
rm "$APP/pion.lock"
"$PIONC" fetch --json "$APP" > /dev/null
cmp "$W/lock1" "$APP/pion.lock" || fail "pion.lock not byte-stable across regeneration"
"$PIONC" build --locked --offline -o "$W/app_bin3" "$APP"
U_FETCH="$("$PIONC" fetch --json "$APP")"
expect "$U_FETCH" "\"name\":\"regex\",\"canon_id\":\"regex__[0-9a-f]*\",\"dir\":\"$ROOT_DIR/std/regex\",\"source\":\"std\"" "git package's std dep resolves to the toolchain std"
cmp "$W/lock1" "$APP/pion.lock" || fail "build --locked rewrote pion.lock"
echo "std_bundled 2) pion.lock reproducible and std-free with git + std deps: OK"

# --- 3) cache: content-hashed, survives a std swap (simulated upgrade) --------
cp -R "$ROOT_DIR/std" "$W/stdA"
mkdir -p "$W/srcA" "$W/srcB"
mv "$W/stdA" "$W/srcA/std"
cp -R "$W/srcA/std" "$W/srcB/std"
# "Upgrade": the new std's os changes one function body.
sed 's/^  128 + sig$/  200 + sig/' "$W/srcA/std/os/os.pion" > "$W/srcB/std/os/os.pion"
! cmp -s "$W/srcA/std/os/os.pion" "$W/srcB/std/os/os.pion" || fail "test setup: os.pion edit did not apply"
cat > "$APP/src/sig.pion" <<'EOF'
import "os"

pub fn sig_code() -> Int {
  os::exit_code_for_signal(1)
}
EOF
cat > "$APP/sig_test.pion" <<'EOF'
test "std os exit code" {
  debug_assert(sig_code() == 129, "exit_code_for_signal(1) == 129")
}
EOF
export PION_CACHE_DIR="$W/cas3"
e2e_seed_ccver "$PION_CACHE_DIR"
PION_SRC="$W/srcA" "$PIONC" build --locked --offline --diag-compile="$W/d1.json" -o "$W/c1" "$APP"
# Six package objects (std/os now depends on std/ioerr: one more than before).
set -- $(cas_counts "$W/d1.json"); [ "$1" = 0 ] && [ "$2" = 6 ] || fail "cold build: expected 0 hit / 6 miss, got $1/$2"
PION_SRC="$W/srcA" "$PIONC" build --locked --offline --diag-compile="$W/d2.json" -o "$W/c2" "$APP"
set -- $(cas_counts "$W/d2.json"); [ "$1" = 6 ] && [ "$2" = 0 ] || fail "unchanged std: expected 6 hit / 0 miss, got $1/$2"
expect "$(PION_SRC="$W/srcA" "$PIONC" test --locked --offline --json "$APP")" '"passed":1,"failed":0' "test against std A"
PION_SRC="$W/srcB" "$PIONC" build --locked --offline --diag-compile="$W/d3.json" -o "$W/c3" "$APP"
set -- $(cas_counts "$W/d3.json"); [ "$1" -ge 1 ] && [ "$2" -ge 1 ] || fail "changed std/os: expected a miss for os and hits for the rest, got $1/$2"
cmp "$W/lock1" "$APP/pion.lock" || fail "std swap under --locked changed pion.lock"
set +e
TB="$(PION_SRC="$W/srcB" "$PIONC" test --locked --offline --json "$APP" 2>/dev/null)"
set -e
expect "$TB" '"failed":1' "test binary rebuilt against the upgraded std (no stale testbin hit)"
FETCH_B="$(PION_SRC="$W/srcB" "$PIONC" fetch --json "$APP")"
expect "$FETCH_B" "\"dir\":\"$W/srcB/std/os\"" "PION_SRC/std takes precedence"
OS_A="$(printf '%s' "$FETCH" | python3 -S -c 'import json,sys; print([p["canon_id"] for p in json.load(sys.stdin)["packages"] if p["name"]=="os"][0])')"
expect "$FETCH_B" "\"canon_id\":\"$OS_A\"" "canon_id of std os is independent of the std location"
PION_SRC="$W/srcB" "$PIONC" build --locked --offline --diag-compile="$W/d4.json" -o "$W/c4" "$APP"
set -- $(cas_counts "$W/d4.json"); [ "$2" = 0 ] || fail "rebuilt std: expected 0 miss, got $2"
export PION_CACHE_DIR="$ORIG_CACHE_DIR"
echo "std_bundled 3) std edits miss, unchanged hit, std swap under --locked rebuilds: OK"

# --- 6) diagnostics: exclusivity (line numbers), unknown name, missing std ----
BAD="$W/bad"
mkdir -p "$BAD/src"
printf 'pub fn main(world : World) -> Int {\n  0\n}\n' > "$BAD/src/main.pion"
for DEP in 'os = { std = true, path = "../os" }' \
           'os = { std = true, git = "https://example.com/pion.git", subdir = "std/os" }' \
           'os = { std = true, registry = "https://example.com/index.git" }' \
           'os = { std = true, workspace = true }'; do
  printf '[package]\nname = "bad"\nversion = "0.1.0"\n\n[dependencies]\n%s\n' "$DEP" > "$BAD/pion.toml"
  set +e
  E="$("$PIONC" check --json "$BAD")"
  set -e
  expect "$E" '"ok":false' "exclusive std ($DEP)"
  expect "$E" 'pion.toml line 6' "line number ($DEP)"
  expect "$E" 'cannot combine `std = true`' "message ($DEP)"
done
printf '[package]\nname = "bad"\nversion = "0.1.0"\n\n[dependencies]\nnope = { std = true }\n' > "$BAD/pion.toml"
set +e
E="$("$PIONC" check --json "$BAD")"
set -e
expect "$E" '^{"ok":false,"code":"E_STD_UNKNOWN_PACKAGE","error":"' "unknown std package json"
expect "$E" 'available: [a-z, ]*json, [a-z, ]*os, proc' "unknown std lists packages"
set +e
E="$("$PIONC" build "$BAD" 2>&1)"
set -e
expect "$E" 'error\[E_STD_UNKNOWN_PACKAGE\]' "unknown std package text"
mkdir -p "$W/bare/bin"
cp "$PIONC" "$W/bare/bin/pionc"
printf '[package]\nname = "bad"\nversion = "0.1.0"\n\n[dependencies]\nos = { std = true }\n' > "$BAD/pion.toml"
set +e
E="$("$W/bare/bin/pionc" check --json "$BAD")"
set -e
expect "$E" '^{"ok":false,"code":"E_STD_NOT_FOUND","error":"' "missing std json"
expect "$E" 'PION_SRC=' "missing std names the fix"
echo "std_bundled 6) E_STD_UNKNOWN_PACKAGE / E_STD_NOT_FOUND / exclusivity with line numbers: OK"

# --- 7) W_STD_DUPLICATE: std os next to a git copy of std/os -----------------
PREPO="$W/repos/pioncopy"
mkdir -p "$PREPO/std"
cp -R "$ROOT_DIR/std/os" "$PREPO/std/os"
cp -R "$ROOT_DIR/std/ioerr" "$PREPO/std/ioerr" # std/os's path dependency
rm -rf "$PREPO/std/os/e2e"
(cd "$PREPO" && $G init -q && $G add -A && $G commit -q -m copy)
DUP="$W/dup"
mkdir -p "$DUP/src"
cat > "$DUP/pion.toml" <<EOF
[package]
name = "dup"
version = "0.1.0"

[native]
allow_deps = ["ioerr", "os"]

[dependencies]
os = { std = true }
gos = { package = "os", git = "file://$PREPO", subdir = "std/os" }
EOF
printf 'import "os"\nimport "gos"\n\npub fn main(world : World) -> Int {\n  os::pid(world) - gos::pid(world)\n}\n' > "$DUP/src/main.pion"
DCHK="$("$PIONC" check --json "$DUP")"
expect "$DCHK" '^{"ok":true,"diagnostics":\[\],"warnings":\[{"code":"W_STD_DUPLICATE"' "check warns on std + git std/os"
expect "$DCHK" '"code":"W_STD_DUPLICATE","package":"os"' "warning for os"
# The git copy of std/os brings its own std/ioerr (a path dependency): warned too.
expect "$DCHK" '"code":"W_STD_DUPLICATE","package":"ioerr"' "warning for os's ioerr"
expect "$DCHK" 'os = { std = true }' "warning fixit"
DLINT="$("$PIONC" lint --json "$DUP")"
expect "$DLINT" '"code":"W_STD_DUPLICATE"' "lint warns on std + git std/os"
# The copies W_STD_DUPLICATE reports are not reported again as W_DUPLICATE_PACKAGE.
expect_not "$DCHK" 'W_DUPLICATE_PACKAGE' "check: std duplicate only once"
expect_not "$DLINT" 'W_DUPLICATE_PACKAGE' "lint: std duplicate only once"
DSRV="$(printf '{"id":1}\n{"id":2,"quit":true}\n' | "$PIONC" check --server "$DUP" | sed -n 1p)"
expect "$DSRV" '^{"id":1,"ok":true,"diagnostics":\[\],"warnings":\[{"code":"W_STD_DUPLICATE"' "check --server warns on std + git std/os"
expect_not "$DSRV" 'W_DUPLICATE_PACKAGE' "check --server: std duplicate only once"
# A third copy of os outside any std/ directory is a W_DUPLICATE_PACKAGE next
# to std os (the std/ copy stays W_STD_DUPLICATE only).
mkdir -p "$W/vend"
cp -R "$PREPO/std/os" "$W/vend/os"
cp -R "$PREPO/std/ioerr" "$W/vend/ioerr"
cp "$DUP/pion.toml" "$W/dup_toml_before"
echo 'vos = { package = "os", path = "../vend/os" }' >> "$DUP/pion.toml"
DCHK3="$("$PIONC" check --json "$DUP")"
expect "$DCHK3" '^{"ok":true,"diagnostics":\[\],"warnings":\[{"code":"W_STD_DUPLICATE"' "check still ok with a third os copy"
expect "$DCHK3" '"code":"W_DUPLICATE_PACKAGE","package":"ioerr","sources":\["path ../vend/ioerr","std ioerr"\]' "third ioerr copy is W_DUPLICATE_PACKAGE"
expect "$DCHK3" '"code":"W_DUPLICATE_PACKAGE","package":"os","sources":\["path ../vend/os","std os"\]' "third os copy is W_DUPLICATE_PACKAGE"
expect "$DCHK3" '"W_DUPLICATE_PACKAGE","package":"ioerr".*"W_DUPLICATE_PACKAGE","package":"os"' "W_DUPLICATE_PACKAGE in name order"
expect_not "$DCHK3" '"sources":\[[^]]*pioncopy' "std/ copies stay W_STD_DUPLICATE only"
cp "$W/dup_toml_before" "$DUP/pion.toml"
# Several targets (separate graphs): every W_STD_DUPLICATE first, then every
# W_DUPLICATE_PACKAGE, whatever the target order.
PDUP="$W/pdup"
for d in a b; do
  mkdir -p "$PDUP/$d/zz/src"
  printf '[package]\nname = "zz"\nversion = "0.1.0"\n' > "$PDUP/$d/zz/pion.toml"
  printf 'pub fn z() -> Int {\n  1\n}\n' > "$PDUP/$d/zz/src/lib.pion"
done
mkdir -p "$PDUP/app/src"
printf '[package]\nname = "papp"\nversion = "0.1.0"\n\n[dependencies]\nzz = { path = "../a/zz" }\nzb = { package = "zz", path = "../b/zz" }\n' > "$PDUP/app/pion.toml"
printf 'import "zz"\nimport "zb"\n\npub fn f() -> Int {\n  zz::z() + zb::z()\n}\n' > "$PDUP/app/src/lib.pion"
for order in "$PDUP/app $DUP" "$DUP $PDUP/app"; do
  # shellcheck disable=SC2086
  MT="$("$PIONC" check --json $order)"
  printf '%s' "$MT" | python3 -S -c '
import json, sys
ws = json.loads(sys.stdin.read()).get("warnings") or []
got = [(w["code"], w["package"]) for w in ws]
std = [g for g in got if g[0] == "W_STD_DUPLICATE"]
ok = len(std) == 2 and got[2:] == [("W_DUPLICATE_PACKAGE", "zz")] and got[:2] == std
if not ok:
    sys.stderr.write("FAIL (std_bundled): multi-target warning order %s: %r\n" % (sys.argv[1], got)); sys.exit(1)
' "$order"
done
expect "$("$PIONC" check --json "$APP")" '^{"ok":true,"diagnostics":\[\]\(,"unchecked_test_files":[0-9][0-9]*\)\{0,1\}}$' "no warnings field without duplicates"
echo "std_bundled 7) W_STD_DUPLICATE (+ W_DUPLICATE_PACKAGE beside it) in check/check --server/lint: OK"

# --- 12) review regressions ---------------------------------------------------
# 12a) `pionc update <std pkg>` says it follows pionc (single package, workspace root, member).
cd "$W"
for CASE in single wsroot member; do
  U="$W/upd_$CASE"
  mkdir -p "$U/src"
  printf 'pub fn main(world : World) -> Int {\n  0\n}\n' > "$U/src/main.pion"
  case "$CASE" in
    single) printf '[package]\nname = "u"\nversion = "0.1.0"\n\n[dependencies]\nos = { std = true }\n' > "$U/pion.toml"; UDIR="$U" ;;
    wsroot) printf '[package]\nname = "u"\nversion = "0.1.0"\n\n[workspace]\nmembers = []\n\n[workspace.dependencies]\nos = { std = true }\n' > "$U/pion.toml"; UDIR="$U" ;;
    member)
      printf '[workspace]\nmembers = ["m"]\n\n[workspace.dependencies]\nos = { std = true }\n' > "$U/pion.toml"
      mkdir -p "$U/m/src"
      printf 'pub fn main(world : World) -> Int {\n  0\n}\n' > "$U/m/src/main.pion"
      printf '[package]\nname = "m"\nversion = "0.1.0"\n\n[dependencies]\nos = { workspace = true }\n' > "$U/m/pion.toml"
      UDIR="$U/m" ;;
  esac
  set +e
  UJ="$("$PIONC" update --json os "$UDIR")"
  set -e
  expect "$UJ" '^{"ok":false,"error":"`os` is a standard library dependency' "update std dep ($CASE)"
  expect_not "$UJ" 'path dependency' "update std dep is not a path dep ($CASE)"
done
# 12b) a candidate std root counts only if it holds std packages; otherwise the next one is tried.
mkdir -p "$W/emptysrc/std" "$W/lay1/bin" "$W/lay1/share/pion/std" "$W/lay2/bin" "$W/lay2/std"
cp "$PIONC" "$W/lay1/bin/pionc"
cp "$PIONC" "$W/lay2/bin/pionc"
sh "$ROOT_DIR/scripts/stage-std.sh" "$ROOT_DIR/std" "$W/lay2/share/pion/std"
set +e
E="$(PION_SRC="$W/emptysrc" "$W/bare/bin/pionc" check --json "$BAD")"
set -e
expect "$E" '^{"ok":false,"code":"E_STD_NOT_FOUND"' "empty \$PION_SRC/std is not a std root"
expect "$(PION_SRC="$W/emptysrc" "$PIONC" fetch --json "$APP")" "\"dir\":\"$ROOT_DIR/std/os\"" "empty \$PION_SRC/std falls back to <pionc>/../std"
set +e
E="$("$W/lay1/bin/pionc" check --json "$BAD")"
set -e
expect "$E" '^{"ok":false,"code":"E_STD_NOT_FOUND"' "empty share/pion/std is not a std root"
expect "$("$W/lay2/bin/pionc" fetch --json "$APP")" '/lay2/share/pion/std/os","source":"std"' "empty <pionc>/../std does not hide share/pion/std"
mkdir -p "$W/lay3/bin" "$W/lay3/share/pion/std"
cp "$PIONC" "$W/lay3/bin/pionc"
sh "$ROOT_DIR/scripts/stage-std.sh" "$ROOT_DIR/std" "$W/lay3/std"
expect "$("$W/lay3/bin/pionc" fetch --json "$APP")" '/lay3/std/os","source":"std"' "empty share/pion/std falls back to <pionc>/../std"
# 12c) a type mismatch between std http and a git copy names the std source and suggests std = true.
HREPO="$W/repos/httpcopy"
mkdir -p "$HREPO/std"
cp -R "$ROOT_DIR/std/http" "$HREPO/std/http"
(cd "$HREPO" && $G init -q && $G add -A && $G commit -q -m http)
MIS="$W/mis"
mkdir -p "$MIS/src"
cat > "$MIS/pion.toml" <<EOF
[package]
name = "mis"
version = "0.1.0"

[dependencies]
http = { std = true }
ghttp = { package = "http", git = "file://$HREPO", subdir = "std/http" }
EOF
cat > "$MIS/src/main.pion" <<'EOF'
import "http"
import "ghttp"

fn take(f : ghttp::HttpFramer) -> Int {
  0
}

pub fn main(world : World) -> Int {
  take(http::http_framer_new(true))
}
EOF
set +e
MJ="$("$PIONC" check --json "$MIS")"
set -e
expect "$MJ" '"code":"E_TYPE_MISMATCH"' "std vs git http mismatch"
expect "$MJ" 'std http' "mismatch names the std source"
expect_not "$MJ" 'std|http' "mismatch does not print the raw source id"
MFIX="$(printf '%s' "$MJ" | python3 -S -c 'import json, sys; print(" ".join(d.get("fixit", "") for d in json.load(sys.stdin)["diagnostics"]))')"
expect "$MFIX" 'http = { std = true }' "mismatch fixit suggests std = true"
echo "std_bundled 12) update std dep, std root validation and fallback, std mismatch fixit: OK"
}

install_and_cli_cases() {
W="$TMP_DIR/part_b"
mkdir -p "$W"
export PION_GIT_CACHE_DIR="$W/git"

# --- 4) tls -> http is the same node as the app's own http ------------------
TLSAPP="$W/tlsapp"
mkdir -p "$TLSAPP/src"
cat > "$TLSAPP/pion.toml" <<'EOF'
[package]
name = "tlsapp"
version = "0.1.0"

[dependencies]
tls = { std = true }
http = { std = true }
EOF
cat > "$TLSAPP/src/main.pion" <<'EOF'
import "tls"
import "http"

fn method_of(r : http::HttpRequest) -> String {
  r.method
}

pub fn read_method(world : World, conn : tls::TlsConn) -> String {
  match tls::tls_read_http_request(world, conn) {
    Ok(req) => method_of(req)
    Err(e) => e
  }
}

pub fn main(world : World) -> Int {
  let q = http::parse_query("a=1")
  io_println(world, "verify=" + tls::tls_config_default().verify_cert.to_string() + " a=" + q.get("a").unwrap_or(""))
  0
}
EOF
CHK="$("$PIONC" check --json "$TLSAPP")"
[ "$CHK" = '{"ok":true,"diagnostics":[]}' ] || fail "tls/http type interop: $CHK"
HTTP_NODES="$("$PIONC" fetch --json "$TLSAPP" | python3 -S -c 'import json,sys; print(sum(1 for p in json.load(sys.stdin)["packages"] if p["name"]=="http"))')"
[ "$HTTP_NODES" = 1 ] || fail "tls's ../http and http = { std = true } must be one node, got $HTTP_NODES"
echo "std_bundled 4) tls -> http unified (std|http), types interoperate: OK"

# --- 5) std json + same-named git json under an alias ------------------------
JREPO="$W/repos/json"
mkdir -p "$JREPO/src"
printf '[package]\nname = "json"\nversion = "9.0.0"\n' > "$JREPO/pion.toml"
printf 'pub fn stringify_int(x : Int) -> String {\n  "other:" + x.to_string()\n}\n' > "$JREPO/src/lib.pion"
(cd "$JREPO" && $G init -q && $G add -A && $G commit -q -m json)
JAPP="$W/japp"
mkdir -p "$JAPP/src"
cat > "$JAPP/pion.toml" <<EOF
[package]
name = "japp"
version = "0.1.0"

[dependencies]
json = { std = true }
rjson = { package = "json", git = "file://$JREPO" }
EOF
cat > "$JAPP/src/main.pion" <<'EOF'
import "json"
import "rjson"

pub fn main(world : World) -> Int {
  io_println(world, json::stringify(json::JsonValue::JInt(2L)) + " " + rjson::stringify_int(2))
  0
}
EOF
JOUT="$("$PIONC" run "$JAPP")"
[ "$JOUT" = "2 other:2" ] || fail "std json + aliased git json printed '$JOUT'"
echo "std_bundled 5) std json and aliased git json coexist: OK"

# --- 8) pionc add --std, doctor ---------------------------------------------
ADD="$W/addapp"
mkdir -p "$ADD/src"
printf '[package]\nname = "addapp"\nversion = "0.1.0"\n\n[dependencies]\n' > "$ADD/pion.toml"
printf 'pub fn main(world : World) -> Int {\n  0\n}\n' > "$ADD/src/main.pion"
A1="$("$PIONC" add --json --std regex "$ADD")"
expect "$A1" '"source":"std"' "add --std source"
expect "$A1" '"changed":true' "add --std changed"
grep -qx 'regex = { std = true }' "$ADD/pion.toml" || fail "add --std did not write { std = true }"
A2="$("$PIONC" add --json --std regex "$ADD")"
expect "$A2" '"changed":false' "add --std idempotent"
cp "$ADD/pion.toml" "$W/add_before"
set +e
A3="$("$PIONC" add --json --std nope "$ADD")"
set -e
expect "$A3" '"code":"E_STD_UNKNOWN_PACKAGE"' "add --std unknown"
cmp "$W/add_before" "$ADD/pion.toml" || fail "failed add --std must restore pion.toml"
DOC="$("$PIONC" doctor --json)"
expect "$DOC" "\"std\":{\"path\":\"$ROOT_DIR/std\",\"exists\":true,\"packages\":\[" "doctor std"
for P in json os proc tls; do
  expect "$DOC" "\"packages\":\[[^]]*\"$P\"" "doctor std packages list $P"
done
echo "std_bundled 8) add --std, doctor std: OK"

# --- 9) scripts/install.sh prefix: share/pion/std, tls links with its csrc ----
PREFIX="$W/prefix"
PIONC="$PIONC" sh "$ROOT_DIR/scripts/install.sh" --prefix "$PREFIX" --no-bootstrap > "$W/install.log" 2>&1 ||
  { cat "$W/install.log" >&2; fail "install.sh"; }
[ -f "$PREFIX/share/pion/std/tls/csrc/tls_openssl.c" ] || fail "install.sh did not ship std/tls/csrc"
[ -f "$PREFIX/share/pion/std/tls/pion.toml" ] || fail "install.sh did not ship std/tls/pion.toml"
if find "$PREFIX/share/pion/std" -name '*_test.pion' -o -name '*_test_*' -o -name e2e | grep -q .; then
  fail "install.sh shipped std tests, test-only C fixtures or e2e"
fi
for D in "$ROOT_DIR"/std/*/; do
  P="$(basename -- "$D")"
  [ ! -f "$D/pion.toml" ] || [ -f "$PREFIX/share/pion/std/$P/pion.toml" ] || fail "install.sh did not ship std/$P"
done
(
  export PATH="$PREFIX/bin:$PATH"
  OSAPP="$W/osapp"
  mkdir -p "$OSAPP/src"
  printf '[package]\nname = "osapp"\nversion = "0.1.0"\n\n[dependencies]\nos = { std = true }\n' > "$OSAPP/pion.toml"
  printf 'import "os"\n\npub fn main(world : World) -> Int {\n  if os::pid(world) > 0 { 0 } else { 1 }\n}\n' > "$OSAPP/src/main.pion"
  IFETCH="$(pionc fetch --json "$OSAPP")"
  expect "$IFETCH" "/prefix/share/pion/std/os\",\"source\":\"std\"" "installed prefix resolves share/pion/std"
  FSAPP="$W/fsapp"
  mkdir -p "$FSAPP/src"
  printf '[package]\nname = "fsapp"\nversion = "0.1.0"\n\n[dependencies]\nfs = { std = true }\n' > "$FSAPP/pion.toml"
  printf 'import "fs"\n\npub fn main(world : World) -> Int {\n  io_println(world, fs::join("a", "b"))\n  0\n}\n' > "$FSAPP/src/main.pion"
  [ -n "$(ls "$PREFIX/share/pion/std/fs" 2>/dev/null)" ] || fail "install.sh did not ship std/fs"
  FOUT="$(pionc run --offline "$FSAPP")"
  case "$FOUT" in a/b|'a\b') ;; *) fail "installed std fs app printed '$FOUT'" ;; esac
  if [ "$HAVE_TLS" = 1 ]; then
    pionc build --offline -o "$W/tls_bin" "$TLSAPP"
    TOUT="$("$W/tls_bin")"
    [ "$TOUT" = "verify=true a=1" ] || fail "installed tls app printed '$TOUT'"
  else
    echo "NOTE: OpenSSL development files not found; skipped linking std tls from the prefix"
  fi
)
echo "std_bundled 9) install.sh prefix ships std (csrc, no tests) and links tls: OK"

# --- 10) pionc init: bare init is the unchanged zero-dependency `hello` -------
cd "$W"
"$PIONC" init hello_app > /dev/null
mkdir -p "$W/hello_expect/src"
printf '[package]\nname = "hello_app"\nversion = "0.1.0"\n\n[dependencies]\n' > "$W/hello_expect/pion.toml"
cat > "$W/hello_expect/src/main.pion" <<'EOF'
///| hello_app: generated by `pionc init`.

///|
pub fn greet(who : String) -> String {
  "Hello, " + who + "!"
}

///|
pub fn main(world : World) -> Int {
  io_println(world, greet("hello_app"))
  0
}
EOF
cat > "$W/hello_expect/main_test.pion" <<'EOF'
///| hello_app tests.

///|
test "greet" {
  debug_assert(greet("pion") == "Hello, pion!", "greet")
}
EOF
diff -r "$W/hello_expect" "$W/hello_app" || fail "bare pionc init must keep the previous zero-dependency template byte for byte"
expect "$("$PIONC" init --json --template hello hello2)" '"template":"hello"' "init --template hello"

# --- 11) pionc init --template cli -------------------------------------------
# The skeleton depends on the standard library only (no network), runs its
# tests against the built executable (std/cmdtest, `[test] build_bin`) and
# follows docs/cli-guide.md §1-§3 and §7; README.md says when to move to the
# registry `cli_lex` / `argp` / `cli` packages.
INIT_OUT="$("$PIONC" init --template cli mytool)"
expect "$INIT_OUT" 'docs/cli-guide.md' "init --template cli points to the CLI guide"
for D in ioerr json os; do
  grep -qx "$D = { std = true }" mytool/pion.toml || fail "cli template must depend on std $D"
done
grep -qx 'cmdtest = { std = true }' mytool/pion.toml || fail "cli template tests through std cmdtest"
grep -qx 'build_bin = true' mytool/pion.toml || fail "cli template builds the executable for its tests"
expect_not "$(cat mytool/pion.toml)" 'git' "cli template has no registry dependency"
expect "$(cat mytool/README.md)" 'pionc add cli_lex' "README names cli_lex"
expect "$(cat mytool/README.md)" 'pionc add argp' "README names argp"
expect "$(cat mytool/README.md)" 'docs/cli-guide.md' "README points to the CLI guide"
cd mytool
expect "$("$PIONC" check)" '"ok":true' "cli template check"
expect "$("$PIONC" test --json)" '"failed":0' "cli template test"
expect "$("$PIONC" fmt --check --json)" '"ok":true' "cli template fmt --check"
[ "$("$PIONC" lint --json)" = '{"ok":true,"diagnostics":[]}' ] || fail "cli template lint"
[ ! -e pion.lock ] || fail "a standard-library-only package writes no pion.lock"
"$PIONC" build -o "$W/mytool_bin"
B="$W/mytool_bin"
# --help / --version: stdout, exit 0, stderr empty (anywhere before `--`).
for H in --help -h help "greet --help"; do
  run_cli $H
  [ "$(cat "$W/c.rc")" = 0 ] && [ ! -s "$W/c.err" ] || fail "cli $H: exit $(cat "$W/c.rc"), stderr $(cat "$W/c.err")"
  expect "$(cat "$W/c.out")" '^usage: mytool \[--json\] <command>' "cli $H on stdout"
done
[ "$("$B" --version)" = "0.1.0" ] || fail "cli --version"
[ "$("$B" --version --json)" = '{"version":"0.1.0"}' ] || fail "cli --version --json"
[ "$("$B" greet pion)" = "Hello, pion!" ] || fail "cli greet"
[ "$("$B" greet --json)" = '{"greeting":"Hello, world!"}' ] || fail "cli greet --json"
[ "$("$B" greet 'a"b\c' --json)" = '{"greeting":"Hello, a\"b\\c!"}' ] || fail "cli --json escapes through std/json"
# After `--` every word is an argument, `--json` and `-h` included.
[ "$("$B" greet -- --json)" = "Hello, --json!" ] || fail "cli greet -- --json"
[ "$("$B" --json greet -- -h)" = '{"greeting":"Hello, -h!"}' ] || fail "cli --json greet -- -h"
expect "$("$B" cwd --json)" '^{"cwd":"' "cli cwd --json"
# Usage errors: exit 2, nothing on stdout, the reason (an unknown option by
# name) and the usage line on stderr; text even with --json.
for U in "frobnicate|unknown command 'frobnicate'" "greet --bogus|unknown option '--bogus'" "--json -x greet|unknown option '-x'" "greet a b|too many arguments for 'greet'" "cwd x|too many arguments for 'cwd'"; do
  run_cli ${U%%|*}
  [ "$(cat "$W/c.rc")" = 2 ] || fail "cli ${U%%|*}: exit $(cat "$W/c.rc"), want 2"
  [ ! -s "$W/c.out" ] || fail "cli ${U%%|*}: a usage error wrote stdout"
  expect "$(cat "$W/c.err")" "^error: ${U#*|}" "cli ${U%%|*}: the reason on stderr"
  expect "$(cat "$W/c.err")" '^usage: mytool ' "cli ${U%%|*}: the usage line on stderr"
done
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) echo "SKIP: std_bundled 11) cli cwd error path and closed stdout (POSIX: a deleted current directory, SIGPIPE)" ;;
  *)
    # A failure after a successful parse: `error: <message>` on stderr, exit 1;
    # with --json one JSON object with the error kind.
    mkdir "$W/gone_cwd"
    set +e
    (cd "$W/gone_cwd" && rmdir "$W/gone_cwd" && "$B" cwd > "$W/g.out" 2> "$W/g.err")
    GRC=$?
    (mkdir "$W/gone_cwd" && cd "$W/gone_cwd" && rmdir "$W/gone_cwd" && "$B" --json cwd > "$W/gj.out" 2> "$W/gj.err")
    GJRC=$?
    set -e
    [ "$GRC" = 1 ] && [ "$GJRC" = 1 ] || fail "cli cwd in a deleted directory must exit 1, got $GRC / $GJRC"
    [ ! -s "$W/g.out" ] && [ ! -s "$W/gj.out" ] || fail "cli cwd failure wrote stdout"
    expect "$(cat "$W/g.err")" '^error: ..*' "cli cwd error goes to stderr as 'error: <message>'"
    python3 -S -c 'import json, sys; d = json.loads(open(sys.argv[1], encoding="utf-8").read()); assert set(d) == {"error", "kind"} and d["kind"] == "not_found", d' "$W/gj.err" || fail "cli --json cwd error: $(cat "$W/gj.err")"
    # stdout is a pipe whose read end is closed before the program starts, so
    # its first write fails: a reader that went away is not an error (exit 0,
    # stderr empty), for a result and for the help text alike.
    # Any other failure to write stdout after a successful parse is reported
    # like the others: stdout a descriptor opened read-only gives EBADF ->
    # exit 1, and with --json one JSON object (kind "other") on stderr.
    python3 -S - "$B" <<'PY' || fail "cli stdout write failures"
import json, os, subprocess, sys
b = sys.argv[1]
def run(args, out):
    p = subprocess.run([b] + args, stdout=out, stderr=subprocess.PIPE, timeout=60)
    return p.returncode, p.stderr.decode("utf-8")
for args in (["--help"], ["--json", "--help"], ["greet", "pion"], ["--json", "greet"]):
    r, w = os.pipe()
    os.close(r)
    try:
        rc, err = run(args, w)
    finally:
        os.close(w)
    assert rc == 0 and err == "", ("closed pipe", args, rc, err)
ro = os.open(".", os.O_RDONLY)
try:
    rc, err = run(["--help"], ro)
    assert rc == 1 and err.startswith("error: "), ("read-only stdout", rc, err)
    rc, err = run(["--json", "--help"], ro)
    d = json.loads(err)
    assert rc == 1 and set(d) == {"error", "kind"} and d["kind"], ("read-only stdout --json", rc, err)
finally:
    os.close(ro)
PY
    ;;
esac
[ "$("$PIONC" run -- greet run)" = "Hello, run!" ] || fail "pionc run -- greet"
expect "$("$PIONC" run -- --help)" '^usage: mytool' "pionc run -- --help"
# `--version` reads `let VERSION : String = pkg_version()`: bumping pion.toml is the only edit a release needs.
sed 's/^version = "0.1.0"$/version = "0.2.0"/' pion.toml > pion.toml.new && mv pion.toml.new pion.toml
[ "$("$PIONC" run -- --version)" = "0.2.0" ] || fail "cli --version follows pion.toml"
sed 's/^version = "0.2.0"$/version = "0.1.0"/' pion.toml > pion.toml.new && mv pion.toml.new pion.toml
set +e
"$PIONC" run -- frobnicate > /dev/null 2>&1
RRC=$?
set -e
[ "$RRC" = 2 ] || fail "pionc run -- <unknown> must exit 2, got $RRC"
echo "std_bundled 11) init --template cli: check/test/fmt/lint, --help/--version/--json, --, exit 1/2, closed pipe: OK"
}

e2e_pair core_and_diag_cases install_and_cli_cases

echo "std_bundled e2e: ALL CHECKS PASSED"
