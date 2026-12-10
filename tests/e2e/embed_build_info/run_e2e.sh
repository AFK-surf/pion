#!/bin/sh
# Compile-time builtins (SPEC §3.3): `include_str`, `include_bytes`,
# `pkg_version()` and `build_define` + `-D KEY=VALUE`.
#   1. every byte value (small: QBE text path, large: data-object / raw-segment
#      path) read back byte for byte in Native dev/release and Wasm32
#      dev/release, the two paths agreeing;
#   2. error paths through `pionc check --json` (stable codes) and `-D` errors;
#   3. CAS: editing an embedded byte rebuilds only its package, nothing changed
#      hits, a new `-D` value misses, `-D` order and unused keys hit, a
#      `pion.toml` version change misses;
#   4. script mode (`run -e` resolves against the working directory, a
#      shebang script against its own directory) and `--emit-ssa` staying
#      self-contained.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
W="$TMP_DIR/ws"
mkdir -p "$W/app/src/data" "$W/lib/src" "$W/outside"
cd "$TMP_DIR"

fail() {
  echo "FAIL: embed_build_info: $*" >&2
  exit 1
}

# --- fixtures -----------------------------------------------------------------
python3 - "$W" <<'PY'
import os, random, sys
w = sys.argv[1]
small = bytes(range(256))
rnd = random.Random(7)
large = bytes(rnd.getrandbits(8) for _ in range(300000)) + bytes(range(256))
open(os.path.join(w, "app/src/data/small.bin"), "wb").write(small)
open(os.path.join(w, "app/src/data/large.bin"), "wb").write(large)
open(os.path.join(w, "app/src/data/help.txt"), "wb").write(b"h\xc3\xa9llo \"embed\"\n\\n\t\xe2\x9c\x93\n")
open(os.path.join(w, "lib/src/banner.txt"), "wb").write(b"lib-banner")
open(os.path.join(w, "lib/src/tiny.bin"), "wb").write(bytes([0, 200, 255, 7]))
def fnv(b):
    h = 1469598103934665603
    for x in b:
        h = ((h ^ x) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return h - (1 << 64) if h >= 1 << 63 else h
open(os.path.join(w, "expect.txt"), "w", newline="\n").write(
    "%d:%d\n%d:%d\n" % (len(small), fnv(small), len(large), fnv(large)))
PY
cat > "$W/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "1.4.2"

[dependencies]
lib = { path = "../lib" }
EOF
cat > "$W/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.3.0"
EOF
cat > "$W/lib/src/lib.pion" <<'EOF'
pub fn banner() -> String {
  include_str("banner.txt") + "@" + pkg_version()
}

pub fn tiny() -> ImmBytes {
  include_bytes("tiny.bin")
}
EOF
# A second source embedding the same files (one constant per source, one blob).
cat > "$W/app/src/again.pion" <<'EOF'
fn again_len() -> Int {
  include_bytes("data/large.bin").length() + include_bytes("data/small.bin").length()
}
EOF
cat > "$W/app/src/app_test.pion" <<'EOF'
test "embedded files in a test binary" {
  debug_assert(again_len() == 300256 + 256, "lengths")
  debug_assert(include_bytes("data/large.bin")[300255] == 255.to_byte(), "last byte")
}
EOF
cat > "$W/app/src/main.pion" <<'EOF'
import "lib"

fn digest(b : ImmBytes) -> String {
  let mut h = 1469598103934665603L
  let mut i = 0
  while i < b.length() {
    h = (h ^ b[i].to_int().to_int64()) * 1099511628211L
    i = i + 1
  }
  b.length().to_string() + ":" + h.to_string()
}

pub fn main(world : World) -> Int {
  io_println(world, digest(include_bytes("data/small.bin")))
  io_println(world, digest(include_bytes("data/large.bin")))
  // The same file twice shares one static object.
  let a = include_bytes("data/small.bin")
  let b = include_bytes("data/small.bin")
  io_println(world, if physical_equal(a, b) { "shared" } else { "copied" })
  io_print(world, include_str("data/help.txt"))
  io_println(world, "app " + pkg_version() + " / " + lib::banner())
  // A dependency's small embedded constant, read across the package boundary.
  let t = lib::tiny()
  io_println(world, "tiny " + t.length().to_string() + " " + t[1].to_int().to_string() + " " + t[2].to_int().to_string())
  match build_define("GIT_SHA") {
    Some(v) => io_println(world, "sha=[" + v + "]")
    None => io_println(world, "sha=none")
  }
  0
}
EOF
EXP_DIGESTS="$(tr -d '\r' < "$W/expect.txt")"
EXP_TAIL="shared
héllo \"embed\"
\\n	✓
app 1.4.2 / lib-banner@0.3.0
tiny 4 200 255"

check_out() { # <label> <output> <sha line>
  # Windows consoles write CRLF; the program's own bytes are what is checked.
  set -- "$1" "$(printf '%s' "$2" | tr -d '\r')" "$3"
  want="$EXP_DIGESTS
$EXP_TAIL
$3"
  [ "$2" = "$want" ] || fail "$1: got
$2
want
$want"
  echo "embed_build_info $1 ok"
}

# --- 1. four modes, both paths ------------------------------------------------
for MODE in dev release; do
  FLAG=""
  [ "$MODE" = "release" ] && FLAG="--release"
  "$PIONC" build $FLAG -D GIT_SHA=abc123 -o "$TMP_DIR/app_$MODE" "$W/app"
  check_out "native $MODE" "$("$TMP_DIR/app_$MODE")" "sha=[abc123]"
done
BIN_BYTES=$(wc -c < "$TMP_DIR/app_release" | tr -d ' ')
[ "$BIN_BYTES" -gt 300000 ] || fail "native binary ($BIN_BYTES B) lacks the 300 KB blob"
if command -v node >/dev/null 2>&1; then
  for MODE in dev release; do
    FLAG=""
    [ "$MODE" = "release" ] && FLAG="--release"
    "$PIONC" build $FLAG -D GIT_SHA=abc123 --target wasm32 -o "$TMP_DIR/app_$MODE.wasm" "$W/app"
    check_out "wasm32 $MODE" "$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/app_$MODE.wasm")" "sha=[abc123]"
  done
else
  echo "SKIP: embed_build_info wasm32 (node not found)"
fi
"$PIONC" test "$W/app" > "$TMP_DIR/test.out" 2>&1 || { cat "$TMP_DIR/test.out" >&2; fail "pionc test with embedded files"; }
if command -v node >/dev/null 2>&1; then
  "$PIONC" test --target wasm32 "$W/app" > "$TMP_DIR/test.out" 2>&1 || { cat "$TMP_DIR/test.out" >&2; fail "pionc test --target wasm32 with embedded files"; }
fi
echo "embed_build_info pionc test ok"
# A blob only an unused function embeds is dropped by the linker's section GC.
U="$TMP_DIR/unused"
mkdir -p "$U"
cp "$W/app/src/data/large.bin" "$U/large.bin"
printf 'fn never() -> Int {\n  include_bytes("large.bin").length()\n}\n\npub fn main(world : World) -> Int {\n  io_println(world, "u")\n  0\n}\n' > "$U/main.pion"
"$PIONC" build --release -o "$TMP_DIR/unused_bin" "$U/main.pion"
[ "$("$TMP_DIR/unused_bin" | tr -d '\r')" = "u" ] || fail "unused blob program"
UB=$(wc -c < "$TMP_DIR/unused_bin" | tr -d ' ')
[ "$UB" -lt 300000 ] || fail "unused 300 KB blob kept in the binary ($UB B)"
echo "embed_build_info unused blob dropped ($UB B)"
# Self-contained outputs keep large blobs in the QBE text (no external symbol).
"$PIONC" build -D GIT_SHA=abc123 --emit-ssa "$TMP_DIR/app.ssa" -o "$TMP_DIR/app_ssa" "$W/app"
if grep -q 'pion_embed_[0-9a-f]\{64\}' "$TMP_DIR/app.ssa"; then
  fail "--emit-ssa references an external blob symbol"
fi
check_out "native --emit-ssa build" "$("$TMP_DIR/app_ssa")" "sha=[abc123]"

# --- 2. error paths -------------------------------------------------------------
E="$TMP_DIR/errpkg"
mkdir -p "$E/src/sub" "$TMP_DIR/outside"
cat > "$E/pion.toml" <<'EOF'
[package]
name = "errpkg"
version = "9.9.9"
EOF
printf 'secret' > "$TMP_DIR/outside/s.txt"
printf 'ok' > "$E/src/sub/ok.txt"
printf '\377\376' > "$E/src/bad.txt"
# A file over the include_str limit stays refused after include_bytes read it.
python3 -c 'import sys; open(sys.argv[1], "wb").write(b"a" * ((16 << 20) + 100))' "$TMP_DIR/str_cap.txt"
mkdir -p "$TMP_DIR/cap"
cp "$TMP_DIR/str_cap.txt" "$TMP_DIR/cap/big.txt"
printf 'pub fn main(world : World) -> Int {\n  let b = include_bytes("big.txt")\n  io_println(world, include_str("big.txt") + b.length().to_string())\n  0\n}\n' > "$TMP_DIR/cap/main.pion"
set +e
CAPJ="$("$PIONC" check --json "$TMP_DIR/cap/main.pion")"
set -e
case "$CAPJ" in *E_EMBED_TOO_LARGE*) ;; *) fail "include_str limit after include_bytes: $CAPJ" ;; esac
# Sparse files over the 16 MiB / 256 MiB limits: refused from their size alone.
python3 -c 'import sys
for p, n in ((sys.argv[1], (16 << 20) + 1), (sys.argv[2], (256 << 20) + 1)):
    f = open(p, "wb"); f.seek(n - 1); f.write(b"x"); f.close()' "$E/src/huge.txt" "$E/src/huge.bin"
SYMLINKS=1
ln -s ../../outside/s.txt "$E/src/link.txt" 2>/dev/null || SYMLINKS=0
# MSYS `ln -s` may silently copy instead: only a real link counts.
if [ "$SYMLINKS" = "1" ] && [ ! -L "$E/src/link.txt" ]; then
  rm -f "$E/src/link.txt"
  SYMLINKS=0
fi
cat > "$E/src/main.pion" <<'EOF'
fn arg() -> String {
  "x"
}

#verify
fn pure(x : Int) -> Int {
  let _ = pkg_version()
  x
}

pub fn main(world : World) -> Int {
  io_println(world, include_str("nope.txt"))
  io_println(world, include_str("../../outside/s.txt"))
  io_println(world, include_str("bad.txt"))
  io_println(world, include_str(arg()))
  io_println(world, include_str("/etc/hosts"))
  io_println(world, include_str("sub\\ok.txt"))
  io_println(world, include_str("sub/"))
  io_println(world, include_str(""))
  io_println(world, include_str("sub"))
  io_println(world, include_str("C:/Windows/win.ini"))
  io_println(world, include_str("C:win.ini"))
  io_println(world, include_str("//server/share/x.txt"))
  io_println(world, include_str("a\0b"))
  io_println(world, include_str("."))
  io_println(world, include_str("../.."))
  io_println(world, include_str("huge.txt"))
  io_println(world, include_bytes("huge.bin").length().to_string())
  let _ = build_define("not a key")
  io_println(world, include_str("sub/ok.txt") + "\{pure(1)}")
  0
}
EOF
if [ "$SYMLINKS" = "1" ]; then
  ln -s loop_b.txt "$E/src/loop_a.txt"
  ln -s loop_a.txt "$E/src/loop_b.txt"
  printf '\nfn via_link() -> String {\n  include_str("link.txt") + include_str("loop_a.txt")\n}\n' >> "$E/src/main.pion"
fi
set +e
CJ="$("$PIONC" check --json "$E")"
set -e
CODES="$(printf '%s' "$CJ" | python3 -c 'import json,sys; print(",".join(d["code"] for d in json.load(sys.stdin)["diagnostics"]))')"
WANT="E_EMBED_NOT_FOUND,E_EMBED_ESCAPE,E_EMBED_INVALID_UTF8,E_EMBED_ARG,E_EMBED_ESCAPE,E_EMBED_PATH,E_EMBED_NOT_FILE,E_EMBED_PATH,E_EMBED_NOT_FILE"
WANT="$WANT,E_EMBED_ESCAPE,E_EMBED_ESCAPE,E_EMBED_ESCAPE,E_EMBED_PATH,E_EMBED_NOT_FILE,E_EMBED_ESCAPE,E_EMBED_TOO_LARGE,E_EMBED_TOO_LARGE,E_EMBED_ARG"
[ "$SYMLINKS" = "1" ] && WANT="$WANT,E_EMBED_ESCAPE,E_EMBED_NOT_FOUND"
WANT="$WANT,E_VERIFY_EMBED"
[ "$CODES" = "$WANT" ] || fail "check --json codes: got $CODES want $WANT
$CJ"
[ "$SYMLINKS" = "1" ] || echo "SKIP: embed_build_info symlink escape (no symlinks)"
printf '%s' "$CJ" | python3 -c '
import json, sys
d = json.load(sys.stdin)["diagnostics"]
assert all(x["fixit"] for x in d), "every diagnostic carries a fix-it"
assert d[0]["line"] == 12 and d[0]["col"] == 21, d[0]
' || fail "diagnostic shape"
echo "embed_build_info check --json errors ok"

# Windows device names and letter case: always an embed error or the real file,
# never a device read (which differ by host, so only the code family is fixed).
D="$TMP_DIR/devpkg"
mkdir -p "$D/sub"
printf 'ok' > "$D/sub/ok.txt"
printf 'pub fn main(world : World) -> Int {\n  io_println(world, include_str("NUL") + include_str("CON") + include_str("sub/aux.txt") + include_str("sub/con.txt"))\n  0\n}\n' > "$D/main.pion"
set +e
DJ="$("$PIONC" check --json "$D/main.pion")"
set -e
printf '%s' "$DJ" | python3 -c '
import json, sys
d = json.load(sys.stdin)["diagnostics"]
assert len(d) == 4 and all(x["code"].startswith("E_EMBED_") for x in d), d
' || fail "device names: $DJ"
printf 'pub fn main(world : World) -> Int {\n  io_println(world, include_str("SUB/OK.TXT"))\n  0\n}\n' > "$D/case.pion"
if [ -f "$D/SUB/OK.TXT" ]; then
  [ "$("$PIONC" run "$D/case.pion" | tr -d '\r')" = "ok" ] || fail "case-insensitive file system: other letter case"
else
  set +e
  CJ2="$("$PIONC" check --json "$D/case.pion")"
  set -e
  case "$CJ2" in *E_EMBED_NOT_FOUND*) ;; *) fail "case-sensitive file system: $CJ2" ;; esac
fi
# CRLF text is embedded byte for byte.
printf 'a\r\nb\r\n' > "$D/crlf.txt"
printf 'pub fn main(world : World) -> Int {\n  let s = include_str("crlf.txt")\n  let mut cr = 0\n  let mut i = 0\n  while i < s.length() {\n    if s.code_unit_at(i) == 13 {\n      cr = cr + 1\n    }\n    i = i + 1\n  }\n  io_println(world, s.length().to_string() + " " + cr.to_string())\n  0\n}\n' > "$D/crlf.pion"
[ "$("$PIONC" run "$D/crlf.pion" | tr -d '\r')" = "6 2" ] || fail "CRLF not kept"
echo "embed_build_info device names, letter case, CRLF ok"

for BAD in "-D" "-D NOEQ" "-D 1X=v" "-D A=1 -D A=2"; do
  set +e
  # shellcheck disable=SC2086
  MSG="$("$PIONC" build $BAD -o "$TMP_DIR/never" "$W/app" 2>&1)"
  RC=$?
  set -e
  [ "$RC" -ne 0 ] || fail "\`$BAD\` accepted"
  case "$MSG" in
    *E_INVALID_ARGS*KEY=VALUE* | *E_INVALID_ARGS*"must match"* | *E_INVALID_ARGS*"pass it once"* | *E_INVALID_ARGS*"=VALUE"*) ;;
    *) fail "\`$BAD\`: $MSG" ;;
  esac
done
RJ="$("$PIONC" run -D 1X=v --json "$W/app" 2>&1 || true)"
case "$RJ" in '{"ok":false'*E_INVALID_ARGS*) ;; *) fail "run --json -D error is not JSON: $RJ" ;; esac
"$PIONC" build -D A=1 -D A=1 -DB=x=y -o "$TMP_DIR/dup_ok" "$W/app" >/dev/null || fail "repeated identical -D rejected"
echo "embed_build_info -D errors ok"

# --- 3. CAS ----------------------------------------------------------------------
build_diag() { # <out> <extra args...>
  out="$1"
  shift
  "$PIONC" build "$@" --diag-compile="$TMP_DIR/d.json" -o "$out" "$W/app"
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1]))["cas"]; print("%d/%d" % (c["hit"], c["miss"]))' "$TMP_DIR/d.json"
}
R="$(build_diag "$TMP_DIR/c0" -D GIT_SHA=abc123)"
[ "$R" = "2/0" ] || fail "unchanged rebuild: hit/miss $R, want 2/0"
R="$(build_diag "$TMP_DIR/c1" -D Z_UNUSED=1 -D GIT_SHA=abc123)"
[ "$R" = "2/0" ] || fail "-D order + unused key: hit/miss $R, want 2/0"
R="$(build_diag "$TMP_DIR/c2" -D GIT_SHA=def456)"
[ "$R" = "1/1" ] || fail "new -D value: hit/miss $R, want 1/1 (lib hits)"
[ "$("$TMP_DIR/c2" | tail -1 | tr -d '\r')" = "sha=[def456]" ] || fail "new -D value not used"
# Without GIT_SHA the app was already built once (the repeated -D check).
R="$(build_diag "$TMP_DIR/c3")"
[ "$R" = "2/0" ] || fail "no -D: hit/miss $R, want 2/0"
[ "$("$TMP_DIR/c3" | tail -1 | tr -d '\r')" = "sha=none" ] || fail "undefined key is None"
# One embedded byte of the app's large blob: only the app rebuilds.
python3 -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[1000]^=1; open(p,"wb").write(bytes(b))' "$W/app/src/data/large.bin"
R="$(build_diag "$TMP_DIR/c4")"
[ "$R" = "1/1" ] || fail "edited embedded byte: hit/miss $R, want 1/1"
[ "$("$TMP_DIR/c4" | sed -n 2p | tr -d '\r')" != "$(echo "$EXP_DIGESTS" | sed -n 2p)" ] || fail "edited blob not re-embedded"
R="$(build_diag "$TMP_DIR/c5")"
[ "$R" = "2/0" ] || fail "rebuild after edit: hit/miss $R, want 2/0"
# The dependency's embedded file: lib misses (and app, which inlines across packages).
printf 'lib-banner2' > "$W/lib/src/banner.txt"
R="$(build_diag "$TMP_DIR/c6")"
case "$R" in */0) fail "edited dependency file: hit/miss $R, want a miss" ;; esac
[ "$("$TMP_DIR/c6" | grep '^app ' | tr -d '\r')" = "app 1.4.2 / lib-banner2@0.3.0" ] || fail "dependency file not re-embedded"
sed 's/^version = "1.4.2"/version = "1.5.0"/' "$W/app/pion.toml" > "$W/app/pion.toml.new"
mv "$W/app/pion.toml.new" "$W/app/pion.toml"
R="$(build_diag "$TMP_DIR/c7")"
[ "$R" = "1/1" ] || fail "pion.toml version change: hit/miss $R, want 1/1"
[ "$("$TMP_DIR/c7" | grep '^app ' | tr -d '\r')" = "app 1.5.0 / lib-banner2@0.3.0" ] || fail "new version not used"
echo "embed_build_info CAS keys ok"

# --- 4. script mode ----------------------------------------------------------------
S="$TMP_DIR/scripts"
mkdir -p "$S/d"
printf 'from-cwd' > "$S/msg.txt"
printf 'from-script-dir' > "$S/d/msg.txt"
OUT="$(cd "$S" && "$PIONC" run -e 'io_println(world, include_str("msg.txt"))' | tr -d '\r')"
[ "$OUT" = "from-cwd" ] || fail "run -e base: '$OUT'"
printf '#!/usr/bin/env pionc run\npub fn main(world : World) -> Int {\n  io_println(world, include_str("msg.txt"))\n  0\n}\n' > "$S/d/script.pion"
OUT="$(cd "$S" && "$PIONC" run d/script.pion | tr -d '\r')"
[ "$OUT" = "from-script-dir" ] || fail "script base: '$OUT'"
set +e
OUT="$(cd "$S" && "$PIONC" run -e 'io_println(world, pkg_version())' 2>&1 | tr -d '\r')"
set -e
case "$OUT" in *E_EMBED_NO_VERSION*) ;; *) fail "pkg_version without pion.toml: $OUT" ;; esac
echo "embed_build_info script mode ok"

# --- 5. manifest-less multi-file target (stat-memoized source hashes) -------------
M="$TMP_DIR/md"
mkdir -p "$M"
printf 'one' > "$M/msg.txt"
printf 'pub fn main(world : World) -> Int {\n  io_println(world, include_str("msg.txt") + helper())\n  0\n}\n' > "$M/a.pion"
printf 'fn helper() -> String {\n  "+b"\n}\n' > "$M/b.pion"
"$PIONC" build -o "$TMP_DIR/md1" "$M"
[ "$("$TMP_DIR/md1" | tr -d '\r')" = "one+b" ] || fail "multi-file target"
printf 'two' > "$M/msg.txt"
"$PIONC" build -o "$TMP_DIR/md2" "$M"
[ "$("$TMP_DIR/md2" | tr -d '\r')" = "two+b" ] || fail "embedded file edit behind an unchanged source (stat memo)"
# A memoized source that starts calling a builtin is rescanned.
printf 'fn helper() -> String {\n  "+" + include_str("msg.txt")\n}\n' > "$M/b.pion"
"$PIONC" build -o "$TMP_DIR/md3" "$M"
[ "$("$TMP_DIR/md3" | tr -d '\r')" = "two+two" ] || fail "source gaining a builtin call"
echo "embed_build_info multi-file stat memo ok"
# --- 6. check --server overlays resolve like pionc check ---------------------------
V="$TMP_DIR/srv"
mkdir -p "$V/src"
printf '[package]\nname = "srv"\nversion = "4.5.6"\n' > "$V/pion.toml"
printf 'srv-text' > "$V/src/t.txt"
printf 'pub fn main(world : World) -> Int {\n  io_println(world, "x")\n  0\n}\n' > "$V/src/main.pion"
python3 - > "$TMP_DIR/srv_req.jsonl" <<'PY'
import json
good = 'pub fn main(world : World) -> Int {\n  io_println(world, include_str("t.txt") + pkg_version())\n  0\n}\n'
bad = 'pub fn main(world : World) -> Int {\n  io_println(world, include_str("gone.txt"))\n  0\n}\n'
for r in ({"id": 1, "files": {"src/main.pion": good}}, {"id": 2, "files": {"src/main.pion": bad}}):
    print(json.dumps(r))
PY
"$PIONC" check --server "$V" < "$TMP_DIR/srv_req.jsonl" > "$TMP_DIR/srv_out.jsonl" || fail "check --server exit"
python3 - "$TMP_DIR/srv_out.jsonl" <<'PY' || fail "check --server overlays: $(cat "$TMP_DIR/srv_out.jsonl")"
import json, sys
out = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert out[0]["ok"] and out[0]["diagnostics"] == [], out[0]
assert [d["code"] for d in out[1]["diagnostics"]] == ["E_EMBED_NOT_FOUND"], out[1]
PY
echo "embed_build_info check --server ok"
# --- 7. review probes: the text never carries a resolution ---------------------
R7="$TMP_DIR/p0"
mkdir -p "$R7"
printf 'ok-text' > "$R7/b.txt"
# P0-1: a forged resolution in comments plus a spaced call: resolved by the
# driver like any call (a.txt is missing), never folded from the comment.
cat > "$R7/forge.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, include_str ("a.txt"))
  0
}
//@pion-embed-v1 evil
//@pion-embed include_str 612e747874 ok 6861636b6564
EOF
set +e
FJ="$("$PIONC" check --json "$R7/forge.pion")"
set -e
case "$FJ" in *E_EMBED_NOT_FOUND*) ;; *) fail "forged resolution comment: $FJ" ;; esac
# P0-2: every call spelling resolves, and a comment naming a builtin changes nothing.
mkdir -p "$R7/s1" "$R7/s2" "$R7/o1" "$R7/o2"
cp "$R7/b.txt" "$R7/s1/b.txt"
cp "$R7/b.txt" "$R7/s2/b.txt"
printf 'pub fn main(world : World) -> Int {\n  io_println(world, "b.txt" |> include_str)\n  io_println(world, include_str ("b.txt"))\n  0\n}\n' > "$R7/s1/pipe.pion"
cp "$R7/s1/pipe.pion" "$R7/s2/pipe.pion"
printf '// include_str(\n//@pion-embed-v1 0000\n//@pion-embed include_str 622e747874 ok 6861636b6564\n' >> "$R7/s2/pipe.pion"
"$PIONC" build --emit-ssa "$R7/o1/pipe.ssa" -o "$R7/o1/pipe" "$R7/s1/pipe.pion"
"$PIONC" build --emit-ssa "$R7/o2/pipe.ssa" -o "$R7/o2/pipe" "$R7/s2/pipe.pion"
[ "$("$R7/o1/pipe" | tr -d '\r')" = "ok-text
ok-text" ] || fail "pipe / spaced call forms"
[ "$("$R7/o2/pipe" | tr -d '\r')" = "ok-text
ok-text" ] || fail "pipe / spaced call forms with forged comments"
# (The program, not the binary: the linked output also records where it was built.)
cmp -s "$R7/o1/pipe.ssa" "$R7/o2/pipe.ssa" || fail "trailing comments naming builtins changed the program"
# P0-3: lint --fix on a manifest-less source that embeds, and on a package
# source holding a line that looks like the driver's digest.
printf 'pub fn main(world : World) -> Int {\n  let unused = 1\n  io_println(world, include_str("b.txt"))\n  0\n}\n' > "$R7/lintme.pion"
LJ="$("$PIONC" lint --fix --json "$R7/lintme.pion")"
case "$LJ" in *'"ok":true'*) ;; *) fail "lint --fix manifest-less: $LJ" ;; esac
grep -q 'let unused' "$R7/lintme.pion" && fail "lint --fix did not fix the manifest-less source"
mkdir -p "$R7/lp/src"
printf '[package]\nname = "lp"\nversion = "0.1.0"\n' > "$R7/lp/pion.toml"
printf 'pub fn main(world : World) -> Int {\n//@pion-embed-v1 tag\n  let unused = 1\n  io_println(world, "x")\n  0\n}\n' > "$R7/lp/src/main.pion"
LJ2="$(cd "$R7/lp" && "$PIONC" lint --fix --json)"
case "$LJ2" in *'"ok":true'*) ;; *) fail "lint --fix with a digest-like line: $LJ2" ;; esac
grep -q 'let unused' "$R7/lp/src/main.pion" && fail "lint --fix stopped at a digest-like line"
grep -q '^//@pion-embed-v1 tag$' "$R7/lp/src/main.pion" || fail "lint --fix dropped user text"
echo "embed_build_info review probes ok"
# --- 8. reserved names in every binding form (both name classes, Native and Wasm32) -
RS="$TMP_DIR/reserved"
mkdir -p "$RS"
python3 - "$RS" <<'PY'
import os, sys
d = sys.argv[1]
forms = {
    "top_fn": "fn NAME() -> Int {\n  1\n}\n",
    "top_let": "let NAME : Int = 1\n",
    "extern_fn": 'extern "C" fn NAME() -> Int = "abs"\n',
    "struct": "struct NAME {\n  x : Int\n}\n",
    "enum": "enum NAME {\n  A\n}\n",
    "trait": "trait NAME {\n  fn m(self : Self) -> Int\n}\n",
    "type_param": "fn f[NAME](x : NAME) -> NAME {\n  x\n}\n",
    "local_let": "fn f() -> Int {\n  let NAME = 1\n  NAME\n}\n",
    "local_let_mut": "fn f() -> Int {\n  let mut NAME = 1\n  NAME = 2\n  NAME\n}\n",
    "fn_param": "fn f(NAME : Int) -> Int {\n  NAME\n}\n",
    "closure_param": "fn f() -> Int {\n  let g = fn(NAME : Int) -> Int { NAME }\n  g(1)\n}\n",
    "extern_param": 'extern "C" fn f(NAME : Int) -> Int = "abs"\n',
    "for_in": "fn f() -> Int {\n  for NAME in [1, 2] {\n    let _ = NAME\n  }\n  0\n}\n",
    "for_range": "fn f() -> Int {\n  for NAME in 0..3 {\n    let _ = NAME\n  }\n  0\n}\n",
    "match_bind": "fn f(x : Option[Int]) -> Int {\n  match x {\n    Some(NAME) => NAME\n    None => 0\n  }\n}\n",
    "nested_pat": "fn f(x : Option[(Int, Int)]) -> Int {\n  match x {\n    Some((a, NAME)) => a + NAME\n    None => 0\n  }\n}\n",
    "if_is": "fn f(x : Option[Int]) -> Int {\n  if x is Some(NAME) {\n    NAME\n  } else {\n    0\n  }\n}\n",
    "let_tuple": "fn f() -> Int {\n  let (a, NAME) = (1, 2)\n  a + NAME\n}\n",
    "import_alias": 'import "json" as NAME\n',
    "method": "struct S {\n  x : Int\n}\n\nfn S::NAME(self : S) -> Int {\n  self.x\n}\n",
    "field": "struct S {\n  NAME : Int\n}\n",
    "bare_use": "fn f() -> Int {\n  let _ = NAME\n  0\n}\n",
}
names = ["include_str", "pkg_version", "build_define", "include_bytes",
         "__pion_embedb_" + "0" * 64 + "_9", "__pion_embed_x"]
for i, nm in enumerate(names):
    for k, v in forms.items():
        open(os.path.join(d, "%s_%d.pion" % (k, i)), "w", newline="\n").write(v.replace("NAME", nm))
PY
MISS=""
for f in "$RS"/*.pion; do
  for T in "" "--target wasm32"; do
    set +e
    # shellcheck disable=SC2086
    RJ="$("$PIONC" check --json $T "$f" 2>&1)"
    set -e
    case "$RJ" in *E_EMBED_RESERVED*) ;; *) MISS="$MISS $(basename "$f")[$T]" ;; esac
  done
done
[ -z "$MISS" ] || fail "reserved names accepted in:$MISS"
# Review probe: a user constant named like a large-blob constant never reaches codegen.
mkdir -p "$TMP_DIR/forgeblob"
python3 -c 'import sys; open(sys.argv[1], "wb").write(b"x" * 5500)' "$TMP_DIR/forgeblob/big.bin"
SHA="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$TMP_DIR/forgeblob/big.bin")"
printf 'let __pion_embedb_%s_9999999 : ImmBytes = ImmBytes::from_string("")\npub fn main(world : World) -> Int {\n  let real = include_bytes("big.bin")\n  let fake = __pion_embedb_%s_9999999\n  io_println(world, real.length().to_string() + " " + fake.length().to_string())\n  0\n}\n' "$SHA" "$SHA" > "$TMP_DIR/forgeblob/main.pion"
set +e
FBJ="$("$PIONC" check --json "$TMP_DIR/forgeblob/main.pion" 2>&1)"
FBRC=$?
set -e
[ "$FBRC" -ne 0 ] || fail "forged blob constant passed check"
case "$FBJ" in *E_EMBED_RESERVED*) ;; *) fail "forged blob constant: $FBJ" ;; esac
echo "embed_build_info reserved names ok"

# --- 9. check --server across requests: files change between requests ------------
Q="$TMP_DIR/srv2"
mkdir -p "$Q/src"
printf '[package]\nname = "srv2"\nversion = "1.0.0"\n' > "$Q/pion.toml"
printf '\377\376' > "$Q/src/data.txt"
printf 'A' > "$Q/src/a.txt"
printf 'B' > "$Q/src/b.txt"
printf 'pub fn main(world : World) -> Int {\n  io_println(world, include_str("data.txt"))\n  0\n}\n' > "$Q/src/main.pion"
printf 'test "t" {\n  debug_assert(include_str("a.txt") == "A", "a")\n}\n' > "$Q/src/foo_test.pion"
# Native Windows Python needs Windows paths.
PY_PIONC="$PIONC"
PY_Q="$Q"
if command -v cygpath >/dev/null 2>&1; then
  PY_PIONC="$(cygpath -w "$PIONC")"
  PY_Q="$(cygpath -w "$Q")"
fi
# One server, the disk changing between requests (driven by a FIFO-free
# helper that edits files when it sees each reply).
python3 - "$PY_PIONC" "$PY_Q" <<'PY' || fail "check --server across requests"
import json, os, subprocess, sys
pionc, root = sys.argv[1], sys.argv[2]
src = os.path.join(root, "src")
main = 'pub fn main(world : World) -> Int {\n  io_println(world, include_str("data.txt"))\n  0\n}\n'
test_b = 'test "t" {\n  debug_assert(include_str("b.txt") == "B", "b")\n}\n'
p = subprocess.Popen([pionc, "check", "--server", root], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
def ask(i, **kw):
    r = dict(id=i, **kw)
    p.stdin.write(json.dumps(r) + "\n")
    p.stdin.flush()
    return json.loads(p.stdout.readline())
def codes(r):
    c = [d["code"] for d in r["diagnostics"]]
    return c
def put(name, data):
    with open(os.path.join(src, name), "wb") as f:
        f.write(data)
# invalid UTF-8 -> valid: an overlay re-reads the disk every request
assert codes(ask(1, files={"src/main.pion": main})) == ["E_EMBED_INVALID_UTF8"]
put("data.txt", b"now valid")
assert codes(ask(2, files={"src/main.pion": main})) == []
# deleted between requests
os.remove(os.path.join(src, "data.txt"))
assert codes(ask(3, files={"src/main.pion": main})) == ["E_EMBED_NOT_FOUND"]
put("data.txt", b"back")
assert codes(ask(4, files={"src/main.pion": main})) == []
# Files no request overlays are the snapshot's (sources and embedded files
# alike, as read at start or `reload`): reload after the disk edits above.
p.stdin.write(json.dumps({"id": 50, "reload": True}) + "\n")
p.stdin.flush()
assert json.loads(p.stdout.readline())["ok"]
# overlay of a test file, then the disk version (it keeps its own table)
assert codes(ask(5, include_tests=True, files={"src/foo_test.pion": test_b})) == []
assert codes(ask(6, include_tests=True)) == []
# two different overlays of one path in a row, then the disk again
test_c = test_b.replace("b.txt", "c.txt")
assert codes(ask(7, include_tests=True, files={"src/foo_test.pion": test_c})) == ["E_EMBED_NOT_FOUND"]
assert codes(ask(8, include_tests=True, files={"src/foo_test.pion": test_b})) == []
assert codes(ask(9, include_tests=True)) == []
# disk first, then an overlay of the production file
assert codes(ask(10)) == []
assert codes(ask(11, files={"src/main.pion": main.replace("data.txt", "a.txt")})) == []
p.stdin.close()
p.wait(timeout=60)
PY
echo "embed_build_info check --server across requests ok"
echo "embed_build_info: all ok"
