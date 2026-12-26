#!/bin/sh
# P142 E2E: link-level early cutoff. An edit that leaves every object
# byte-identical reuses the cached executable (bin HIT); an edit that reaches
# codegen, including a shifted panic line, must relink (bin MISS).
set -eu
# Exercise object-only link reuse across changes to the raw package tree.
export PION_NO_PROVENANCE=1

PIONC="${1:-}"
if [ -z "$PIONC" ]; then
  echo "usage: $0 <pionc>" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
export PION_TRACE_CAS=1
mkdir -p "$PION_CACHE_DIR" "$TMP_DIR/app/src"
cat > "$TMP_DIR/app/pion.toml" <<'TOML'
[package]
name = "app"
version = "0.1.0"
TOML
SRC="$TMP_DIR/app/src/main.pion"
cat > "$SRC" <<'PION'
fn check(x : Int) -> Int {
  if x > 3 {
    abort("too big")
  }
  x
}

pub fn main(world : World) -> Int {
  io_println(world, check(world_args(world).length() + 5).to_string())
  0
}
PION

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# build <slot> <expected bin trace word: MISS | HIT>
build() {
  mkdir -p "$TMP_DIR/$1"
  "$PIONC" build --release -o "$TMP_DIR/$1/app" "$TMP_DIR/app" 2> "$TMP_DIR/$1.trace" || {
    cat "$TMP_DIR/$1.trace" >&2
    fail "build $1"
  }
  grep -q "\] bin=app $2 key=" "$TMP_DIR/$1.trace" || {
    cat "$TMP_DIR/$1.trace" >&2
    fail "$1: expected bin $2"
  }
}

bin_key() {
  sed -n 's/.*\] bin=app [A-Z]* key=\([0-9a-f]*\).*/\1/p' "$TMP_DIR/$1.trace" | tail -n 1
}

# Compare two executables. On Darwin, `ld` linker-signs the MISS output while a
# CAS HIT re-signs via `codesign --force --sign -`, changing `LC_CODE_SIGNATURE`
# and `__LINKEDIT` sizes/padding while leaving `LC_UUID` and every code/data
# segment past the Mach-O load-command header byte-identical.
same_bin() {
  if [ "$(uname -s)" = "Darwin" ]; then
    python3 -S - "$TMP_DIR/$1/app" "$TMP_DIR/$2/app" <<'PY'
import struct, sys

def macho_sig(path):
    data = open(path, "rb").read()
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != 0xFEEDFACF:
        sys.exit(2)
    hdr_end = 32 + sizeofcmds
    off = 32
    uuid = None
    segs = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x1B:  # LC_UUID
            uuid = data[off + 8 : off + 24]
        elif cmd == 0x19:  # LC_SEGMENT_64
            name = data[off + 8 : off + 24].split(b"\0", 1)[0]
            fileoff, filesize = struct.unpack_from("<QQ", data, off + 40)
            if name != b"__LINKEDIT":
                start = max(fileoff, hdr_end) if fileoff < hdr_end else fileoff
                segs.append((name, data[start : fileoff + filesize]))
        off += cmdsize
    if uuid is None or not segs:
        sys.exit(2)
    return (uuid, segs)

sys.exit(0 if macho_sig(sys.argv[1]) == macho_sig(sys.argv[2]) else 1)
PY
  else
    cmp -s "$TMP_DIR/$1/app" "$TMP_DIR/$2/app"
  fi
}

panic_line() {
  "$TMP_DIR/$1/app" > /dev/null 2> "$TMP_DIR/$1.err" && fail "$1 should panic"
  sed -n 's/^pion panic at app\/src\/main.pion:\([0-9]*\): too big$/\1/p' "$TMP_DIR/$1.err"
}

build b1 MISS
[ "$(panic_line b1)" = "3" ] || fail "b1 panic line"

# 1. A trailing comment changes the source but no object byte.
printf '// trailing comment\n' >> "$SRC"
build b2 HIT
[ "$(bin_key b1)" = "$(bin_key b2)" ] || fail "b2 must hit the same bin key as b1"
same_bin b1 b2 || fail "b2 must be the cached b1"
[ "$(panic_line b2)" = "3" ] || fail "b2 panic line"

# 2. A leading comment shifts the panic line baked into the SSA: never reuse.
{ printf '// leading comment shifts every line\n'; cat "$SRC"; } > "$SRC.tmp"
mv "$SRC.tmp" "$SRC"
build b3 MISS
[ "$(panic_line b3)" = "4" ] || fail "b3 must report the shifted panic line 4"

# 3. A test block is stripped from release builds: same objects as b3.
printf 'test "t" {\n  debug_assert(check(1) == 1, "c")\n}\n' >> "$SRC"
build b4 HIT
[ "$(bin_key b3)" = "$(bin_key b4)" ] || fail "b4 must hit the same bin key as b3"
same_bin b3 b4 || fail "b4 must be the cached b3"
[ "$(panic_line b4)" = "4" ] || fail "b4 panic line"

# 4. A constant change reaches codegen: relink with the new behaviour.
sed 's/x > 3/x > 30/' "$SRC" > "$SRC.tmp"
mv "$SRC.tmp" "$SRC"
build b5 MISS
[ "$("$TMP_DIR/b5/app")" = "6" ] || fail "b5 output"

# 5. PION_CACHE_SALT must invalidate the content-keyed bin cache even when objects match.
mkdir -p "$TMP_DIR/b6"
PION_CACHE_SALT=alt "$PIONC" build --release -o "$TMP_DIR/b6/app" "$TMP_DIR/app" 2> "$TMP_DIR/b6.trace" || fail "build b6"
grep -q "\] bin=app MISS key=" "$TMP_DIR/b6.trace" || {
  cat "$TMP_DIR/b6.trace" >&2
  fail "b6: expected bin MISS under PION_CACHE_SALT=alt"
}
[ "$(bin_key b5)" != "$(bin_key b6)" ] || fail "b6 under PION_CACHE_SALT=alt must get a distinct bin key"
[ "$("$TMP_DIR/b6/app")" = "6" ] || fail "b6 output"

# 6. One CAS entry per distinct executable (b1/b2 share one, b3/b4 another, b5, b6 salted).
[ "$(ls -1 "$PION_CACHE_DIR/bin" | wc -l | tr -d ' ')" = "4" ] || fail "expected 4 bin entries"

echo "[PASS] p142 link-level content cutoff (comment/test-block reuse, shifted panic line, constant edit, and cache salt relink)"
