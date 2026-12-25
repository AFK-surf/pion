#!/bin/sh
# `LIBRARY_PATH` and the linked-binary caches (`nativebin:` / `testbin:`):
# a `[link] libs` name that resolves to a plain static archive in a
# `LIBRARY_PATH` directory is cached under the archive's content hash
# (`drv_library_path_scan`); anything the key cannot prove bypasses the cache.
#
#   1. cold MISS, warm HIT (`pionc build` and `pionc test`, testmeta too);
#   2. the archive rewritten at the same size and mtime: relinked, new value;
#   3. `dir:` (empty entry = working directory): HIT from a clean cwd, a
#      `liblpx.a` dropped into the cwd changes the key, `:dir` links it;
#   4. `A:B` against `B:A` with two copies: two keys, each right;
#   5. bypass: GNU ld script posing as `liblpx.a` (`INPUT(...)`), thin
#      archive, dynamic library or stub for the name, implicit libraries
#      (`libc.a`, `libgcc_s.so`, `crt1.o`, `specs`), universal file whose
#      slice is no archive, `#pragma comment(lib, ...)` inside an archive
#      member, unreadable directory, an `ar` size field with trailing bytes,
#      an odd last member without its `\n` pad (or another pad byte);
#   5c. an empty directory (and an empty working directory) still caches;
#   6. a dynamic library of another name beside the archive still caches;
#   7. macOS, `CC` unset: links run `ld` directly, never `cc`, and agree with
#      `cc` on every entry form; a package without `libs` shares the binary of
#      a build without `LIBRARY_PATH`; `libSystem.*` there shadows nothing;
#      code that needs the compiler runtime links with and without it.
#
# Usage: sh tests/e2e/libpath_bin_cache/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL (libpath_bin_cache): $*" >&2
  exit 1
}

echo "=== E2E: LIBRARY_PATH static archives in the linked-binary CAS ==="

CC_BIN="${CC:-cc}"
OS="$(uname -s)"
CAS="$TMP_DIR/cas"
APP="$TMP_DIR/app"
CWD="$TMP_DIR/cwd"
# (The working directory stays empty: an empty directory is listed, not
# taken for an unreadable one.)
mkdir -p "$CAS" "$APP/src" "$CWD"

cat > "$APP/pion.toml" <<'EOF'
[package]
name = "lpx_app"
version = "0.1.0"

[link]
libs = ["lpx"]
EOF
cat > "$APP/src/main.pion" <<'EOF'
extern "C" fn lpx_val() -> Int64
fn main(world : World) -> Unit {
  io_println(world, unsafe { lpx_val() }.to_string())
}
EOF
cat > "$APP/src/lpx_test.pion" <<'EOF'
test "lpx_is_7" { debug_assert(unsafe { lpx_val() } == 7L, "expected 7") }
EOF

# mk_obj <out.o> <value> [extra C line]
mk_obj() {
  printf '#include <stdint.h>\n%s\nint64_t lpx_val(void) { return %s; }\n' "${3:-}" "$2" > "$TMP_DIR/lpx_src.c"
  "$CC_BIN" -O2 -c "$TMP_DIR/lpx_src.c" -o "$1"
}
# mk_lib <dir> <value>: <dir>/liblpx.a
mk_lib() {
  mkdir -p "$1"
  mk_obj "$TMP_DIR/lpx_$2.o" "$2"
  rm -f "$1/liblpx.a"
  ar rcs "$1/liblpx.a" "$TMP_DIR/lpx_$2.o"
}

# build <tag> <LIBRARY_PATH>: links into $TMP_DIR/<tag>.bin from $CWD; trace in <tag>.trace
build() {
  (cd "$CWD" && LIBRARY_PATH="$2" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" \
    "$PIONC" build -o "$TMP_DIR/$1.bin" "$APP" 2>"$TMP_DIR/$1.trace") ||
    { cat "$TMP_DIR/$1.trace" >&2; fail "$1: build failed"; }
}
# expect_bin <tag> <HIT|MISS> <value>
expect_bin() {
  grep -q "^\[cas\] bin=lpx_app $2 " "$TMP_DIR/$1.trace" ||
    { cat "$TMP_DIR/$1.trace" >&2; fail "$1: expected nativebin $2"; }
  got="$("$TMP_DIR/$1.bin")"
  [ "$got" = "$3" ] || fail "$1: binary printed $got, expected $3"
}
# expect_bin_state <tag> <HIT|MISS>: the trace only (the value is the caller's)
expect_bin_state() {
  grep -q "^\[cas\] bin=lpx_app $2 " "$TMP_DIR/$1.trace" ||
    { cat "$TMP_DIR/$1.trace" >&2; fail "$1: expected nativebin $2"; }
}
# run_test <tag> <LIBRARY_PATH>: `pionc test`; JSON in <tag>.json, trace in <tag>.trace
run_test() {
  (cd "$CWD" && LIBRARY_PATH="$2" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" \
    "$PIONC" test --json "$APP" >"$TMP_DIR/$1.json" 2>"$TMP_DIR/$1.trace") || true
}
# expect_test <tag> <HIT|MISS|BYPASS> <passed|failed|any>
expect_test() {
  case "$2" in
    HIT) grep -q '^\[cas\] test=.* HIT ' "$TMP_DIR/$1.trace" ;;
    *) grep -q "^\[cas\] test=.* $2 bin=" "$TMP_DIR/$1.trace" ;;
  esac || { cat "$TMP_DIR/$1.trace" >&2; fail "$1: expected testbin $2"; }
  if [ "$3" = any ]; then
    :
  elif [ "$3" = passed ]; then
    grep -q '"failed":0' "$TMP_DIR/$1.json" || { cat "$TMP_DIR/$1.json" >&2; fail "$1: expected the test to pass"; }
  else
    grep -q '"failed":1' "$TMP_DIR/$1.json" || { cat "$TMP_DIR/$1.json" >&2; fail "$1: expected the test to fail (a stale binary)"; }
  fi
}
# expect_bypass <tag> <LIBRARY_PATH> [passed|any]: two `pionc test` runs, both BYPASS
expect_bypass() {
  run_test "$1_a" "$2"
  expect_test "$1_a" BYPASS "${3:-passed}"
  run_test "$1_b" "$2"
  expect_test "$1_b" BYPASS "${3:-passed}"
}

# --- 1. cold MISS, warm HIT ---------------------------------------------------
L1="$TMP_DIR/l1"
mk_lib "$L1" 7
build s1_cold "$L1"
expect_bin s1_cold MISS 7
build s1_warm "$L1"
expect_bin s1_warm HIT 7
run_test s1_test_cold "$L1"
expect_test s1_test_cold MISS passed
run_test s1_test_warm "$L1"
expect_test s1_test_warm HIT passed
grep -q '^\[cas\] testmeta=.* HIT' "$TMP_DIR/s1_test_warm.trace" ||
  { cat "$TMP_DIR/s1_test_warm.trace" >&2; fail "s1_test_warm: expected testmeta HIT"; }
# The same archive under another absolute path (another worktree) shares it.
L1B="$TMP_DIR/l1_copy"
mkdir -p "$L1B"
cp -p "$L1/liblpx.a" "$L1B/liblpx.a"
# (Kept for scenario 6: Apple `ar` stamps member times, so a rebuilt archive
# never has the same bytes there.)
cp -p "$L1/liblpx.a" "$TMP_DIR/liblpx_s1.a"
build s1_moved "$L1B"
expect_bin s1_moved HIT 7

# --- 2. same size, same mtime, other content ----------------------------------
cp -p "$L1/liblpx.a" "$TMP_DIR/liblpx.ref"
mk_obj "$TMP_DIR/lpx_8.o" 8
rm -f "$L1/liblpx.a"
ar rcs "$L1/liblpx.a" "$TMP_DIR/lpx_8.o"
[ "$(wc -c < "$L1/liblpx.a")" -eq "$(wc -c < "$TMP_DIR/liblpx.ref")" ] ||
  fail "s2: the rebuilt archive should keep its size"
touch -r "$TMP_DIR/liblpx.ref" "$L1/liblpx.a"
build s2 "$L1"
expect_bin s2 MISS 8
run_test s2_test "$L1"
expect_test s2_test MISS failed
mk_lib "$L1" 7

# --- 3. empty entry = the working directory -----------------------------------
build s3_cold "$L1:"
expect_bin s3_cold MISS 7
build s3_warm "$L1:"
expect_bin s3_warm HIT 7
mk_lib "$TMP_DIR/shadow" 9
cp "$TMP_DIR/shadow/liblpx.a" "$CWD/liblpx.a"
build s3_shadow "$L1:"
expect_bin s3_shadow MISS 7
build s3_lead ":$L1"
expect_bin s3_lead MISS 9
rm -f "$CWD/liblpx.a"
build s3_clean "$L1:"
expect_bin s3_clean HIT 7

# --- 4. order of entries --------------------------------------------------------
LA="$TMP_DIR/la"
LB="$TMP_DIR/lb"
mk_lib "$LA" 7
mk_lib "$LB" 8
build s4_ab "$LA:$LB"
expect_bin s4_ab MISS 7
build s4_ba "$LB:$LA"
expect_bin s4_ba MISS 8
build s4_ab2 "$LA:$LB"
expect_bin s4_ab2 HIT 7
build s4_ba2 "$LB:$LA"
expect_bin s4_ba2 HIT 8

# --- 5. bypass ------------------------------------------------------------------
if [ "$OS" != "Darwin" ]; then
  # GNU ld runs a text `liblpx.a` as a linker script: its INPUT is unkeyed.
  LS="$TMP_DIR/ldscript"
  mk_lib "$TMP_DIR/ldscript_real" 7
  mkdir -p "$LS"
  printf 'INPUT(%s)\n' "$TMP_DIR/ldscript_real/liblpx.a" > "$LS/liblpx.a"
  expect_bypass s5_ldscript "$LS"
  # A thin archive names its members' files.
  if ar --help 2>&1 | grep -q 'thin'; then
    TH="$TMP_DIR/thin"
    mkdir -p "$TH"
    ar rcsT "$TH/liblpx.a" "$TMP_DIR/lpx_7.o"
    expect_bypass s5_thin "$TH"
  fi
fi

# A dynamic library (or stub) for the same name.
DY="$TMP_DIR/dyn"
mk_lib "$DY" 7
if [ "$OS" = "Darwin" ]; then
  "$CC_BIN" -dynamiclib -o "$DY/liblpx.dylib" "$TMP_DIR/lpx_src.c"
  run_test s5_dyn_a "$DY"
  expect_test s5_dyn_a BYPASS passed
else
  printf '#include <stdint.h>\nint64_t lpx_val(void) { return 7; }\n' > "$TMP_DIR/lpx_dyn.c"
  "$CC_BIN" -shared -fPIC -o "$DY/liblpx.so" "$TMP_DIR/lpx_dyn.c"
  (cd "$CWD" && LD_LIBRARY_PATH="$DY" LIBRARY_PATH="$DY" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" \
    "$PIONC" test --json "$APP" >"$TMP_DIR/s5_dyn.json" 2>"$TMP_DIR/s5_dyn.trace") || true
  expect_test s5_dyn BYPASS passed
fi
# The stub alone (`.tbd` read by ld64; never by a GNU linker, so it still
# links the archive there).
ST="$TMP_DIR/stub"
mk_lib "$ST" 7
if [ "$OS" != "Darwin" ]; then
  printf -- '--- !tapi-tbd\n' > "$ST/liblpx.tbd"
  expect_bypass s5_tbd "$ST"
fi

# Libraries the driver links on its own, startup files and GCC's `specs`.
# (Garbage is enough: GCC and Clang search these entries after the system
# directories, and ld64 links no libc / libgcc_s / crt1.o.)
IMPLICIT="libc.a libgcc_s.so crt1.o specs"
[ "$OS" = "Darwin" ] || IMPLICIT="$IMPLICIT libSystem.tbd"
for f in $IMPLICIT; do
  IM="$TMP_DIR/implicit_$f"
  mk_lib "$IM" 7
  if [ "$f" = "libc.a" ]; then
    ar rcs "$IM/libc.a" "$TMP_DIR/lpx_7.o"
  else
    printf 'x\n' > "$IM/$f"
  fi
  # GCC replaces its built-in specs with this file (the link fails here).
  if [ "$f" = specs ]; then
    expect_bypass "s5_implicit_$f" "$IM" any
  else
    expect_bypass "s5_implicit_$f" "$IM"
  fi
done
# GCC's target subdirectory for startup files.
TD="$TMP_DIR/targetdir"
mk_lib "$TD" 7
mkdir -p "$TD/x86_64-linux-gnu/14"
# GCC takes this one ahead of the system's: a real copy keeps the link working.
CRTI="$("$CC_BIN" -print-file-name=crti.o 2>/dev/null || true)"
if [ -f "$CRTI" ]; then cp "$CRTI" "$TD/x86_64-linux-gnu/14/crti.o"; else printf 'x\n' > "$TD/x86_64-linux-gnu/14/crti.o"; fi
expect_bypass s5_target_subdir "$TD"
# GCC also hands the linker `-L<entry>/<machine>` (and `/<machine>/<version>`):
# an archive there, with no startup file beside it, bypasses as well.
TA="$TMP_DIR/targetdir_lib"
mkdir -p "$TA/x86_64-linux-gnu"
cp -p "$TMP_DIR/liblpx_s1.a" "$TA/x86_64-linux-gnu/liblpx.a"
expect_bypass s5_target_lib "$TA:$L1"
# GCC's multilib sibling `<entry>/../lib`, searched ahead of the system.
SB="$TMP_DIR/sib/entry"
mk_lib "$SB" 7
mkdir -p "$TMP_DIR/sib/lib"
LIBGCC="$("$CC_BIN" -print-libgcc-file-name 2>/dev/null || true)"
if [ -f "$LIBGCC" ]; then cp "$LIBGCC" "$TMP_DIR/sib/lib/libgcc.a"; else printf 'x\n' > "$TMP_DIR/sib/lib/libgcc.a"; fi
expect_bypass s5_sibling "$SB"

# A universal (fat) header whose slice is no archive (e.g. a dylib).
FT="$TMP_DIR/fat"
mkdir -p "$FT"
python3 -S - "$FT/liblpx.a" <<'EOF'
import struct, sys
body = b"\xcf\xfa\xed\xfe" + b"\0" * 60
hdr = struct.pack(">II", 0xCAFEBABE, 1) + struct.pack(">IIIII", 0x0100000C, 0, 4096, len(body), 12)
open(sys.argv[1], "wb").write(hdr + b"\0" * (4096 - len(hdr)) + body)
EOF
run_test s5_fat "$FT"
expect_test s5_fat BYPASS any
grep -q '^\[cas\] test=.* BYPASS .*reason=LIBRARY_PATH$' "$TMP_DIR/s5_fat.trace" ||
  { cat "$TMP_DIR/s5_fat.trace" >&2; fail "s5_fat: expected reason=LIBRARY_PATH"; }
if [ "$OS" = "Darwin" ] && command -v lipo >/dev/null 2>&1; then
  # A real universal archive caches (ld64 reads it).
  UF="$TMP_DIR/fat_ok"
  mkdir -p "$UF"
  mk_obj "$TMP_DIR/lpx_arm.o" 7
  "$CC_BIN" -arch x86_64 -O2 -c "$TMP_DIR/lpx_src.c" -o "$TMP_DIR/lpx_x86.o"
  ar rcs "$TMP_DIR/lpx_arm.a" "$TMP_DIR/lpx_arm.o"
  ar rcs "$TMP_DIR/lpx_x86.a" "$TMP_DIR/lpx_x86.o"
  lipo -create "$TMP_DIR/lpx_arm.a" "$TMP_DIR/lpx_x86.a" -output "$UF/liblpx.a"
  build s5_fat_ok_cold "$UF"
  expect_bin s5_fat_ok_cold MISS 7
  build s5_fat_ok_warm "$UF"
  expect_bin s5_fat_ok_warm HIT 7
fi

# `#pragma comment(lib, ...)` in an archive member: the name would resolve
# through these directories too.
AL="$TMP_DIR/autolink"
mkdir -p "$AL"
# GCC ignores the pragma: on Linux take Clang when there is one. Apple
# clang ignores it too: there a `.linker_option` directive writes the same
# `LC_LINKER_OPTION` load command.
AL_CC="$CC_BIN"
if [ "$OS" = "Darwin" ]; then
  printf '#include <stdint.h>\n__asm__(".linker_option \\"-lm\\"");\nint64_t lpx_val(void) { return 7; }\n' > "$TMP_DIR/lpx_al.c"
else
  if command -v clang >/dev/null 2>&1; then AL_CC=clang; fi
  printf '#include <stdint.h>\n#pragma comment(lib, "m")\nint64_t lpx_val(void) { return 7; }\n' > "$TMP_DIR/lpx_al.c"
fi
"$AL_CC" -O2 -c "$TMP_DIR/lpx_al.c" -o "$TMP_DIR/lpx_al.o"
AL_ON=0
if [ "$OS" = "Darwin" ]; then
  otool -l "$TMP_DIR/lpx_al.o" 2>/dev/null | grep -q LC_LINKER_OPTION && AL_ON=1
elif command -v readelf >/dev/null 2>&1; then
  readelf -S "$TMP_DIR/lpx_al.o" 2>/dev/null | grep -q '\.deplibs' && AL_ON=1
fi
if [ "$AL_ON" = 1 ]; then
  ar rcs "$AL/liblpx.a" "$TMP_DIR/lpx_al.o"
  expect_bypass s5_autolink "$AL"
else
  echo "  (skip autolink member: $AL_CC emits no .deplibs / LC_LINKER_OPTION)"
fi

# An object hidden behind an index member's name (`__.SYMDEF/` after a
# real `/` index): the linker may still take it through the index.
IX="$TMP_DIR/index_member"
mkdir -p "$IX"
python3 -S - "$TMP_DIR/lpx_7.o" "$IX/liblpx.a" <<'EOF'
import sys
obj = open(sys.argv[1], "rb").read()
def member(name, data):
    h = name.ljust(16).encode() + b"0".ljust(12) + b"0".ljust(6) + b"0".ljust(6) + b"644".ljust(8) + str(len(data)).ljust(10).encode() + b"`\n"
    return h + data + (b"\n" if len(data) & 1 else b"")
symtab = (0).to_bytes(4, "big")
open(sys.argv[2], "wb").write(b"!<arch>\n" + member("/", symtab) + member("__.SYMDEF/", obj) + member("lpx.o/", obj))
EOF
expect_bypass s5_index_member "$IX" any

# A FIFO (no writer) where an archive could be: never read, never a hang.
if command -v mkfifo >/dev/null 2>&1; then
  FF="$TMP_DIR/fifo"
  mkdir -p "$FF"
  mkfifo "$FF/liblpx.a"
  expect_bypass s5_fifo "$L1:$FF"
fi

# The same name in another letter case: a case-sensitive file system makes
# `-llpx` skip it, a case-insensitive one opens it. Never keyed as either.
if [ "$OS" != "Darwin" ]; then
  CA="$TMP_DIR/case_a"
  CB="$TMP_DIR/case_b"
  mk_lib "$CA" 7
  mk_lib "$CB" 8
  # (Scenario 4 cached these two archives in this order already.)
  build s5_case_cold "$CA:$CB"
  expect_bin s5_case_cold HIT 7
  mv "$CA/liblpx.a" "$CA/libLpx.a"
  build s5_case "$CA:$CB"
  # (`pionc build` prints no `bin=` line when the binary is not cached.)
  grep -q '^\[cas\] bin=lpx_app \(HIT\|MISS\)' "$TMP_DIR/s5_case.trace" &&
    { cat "$TMP_DIR/s5_case.trace" >&2; fail "s5_case: expected the nativebin cache bypassed"; }
  got="$("$TMP_DIR/s5_case.bin")"
  [ "$got" = 8 ] || fail "s5_case: binary printed $got, expected 8 (a stale 7 is a wrong HIT)"
fi

# A directory the linker can search but not list.
if [ "$(id -u)" != 0 ]; then
  UR="$TMP_DIR/unreadable"
  mk_lib "$UR" 7
  chmod 311 "$UR"
  expect_bypass s5_unreadable "$UR"
  chmod 755 "$UR"
fi

# Malformed archives: an `ar_size` field `<digits><junk>` (the field is
# digits then space padding), and an odd last member whose `\n` pad byte is
# missing or another byte. The control (a real `ar` archive whose last
# member is odd, padded by `ar`) still caches.
mk_obj "$TMP_DIR/lpx_odd.o" 7
if [ $(( $(wc -c < "$TMP_DIR/lpx_odd.o") % 2 )) -eq 0 ]; then
  printf '\0' >> "$TMP_DIR/lpx_odd.o"
fi
OC="$TMP_DIR/ar_odd_ok"
mkdir -p "$OC"
ar rcs "$OC/liblpx.a" "$TMP_DIR/lpx_odd.o"
# ar_edit <src.a> <dst.a> <junk|nopad|badpad>: prints `ok`, or `skip` when
# the last member is even (an archiver that pads members itself)
ar_edit() {
  python3 -S - "$1" "$2" "$3" <<'PYEOF'
import sys
b = bytearray(open(sys.argv[1], "rb").read())
pos, last = 8, None
while pos + 60 <= len(b):
    size = int(bytes(b[pos + 48:pos + 58]).decode().strip())
    last = (pos, size)
    pos += 60 + size + (size & 1)
lp, lsz = last
mode = sys.argv[3]
if mode == "junk":
    b[lp + 48:lp + 58] = (str(lsz) + "abc").ljust(10).encode()
elif lsz & 1 == 0:
    print("skip")
    sys.exit(0)
elif mode == "nopad":
    assert len(b) == lp + 60 + lsz + 1 and b[-1] == 10
    del b[-1]
else:
    b[-1] = 32
open(sys.argv[2], "wb").write(bytes(b))
print("ok")
PYEOF
}
build s5_ar_odd_ok "$OC"
expect_bin_state s5_ar_odd_ok MISS
got="$("$TMP_DIR/s5_ar_odd_ok.bin")"
[ "$got" = 7 ] || fail "s5_ar_odd_ok: binary printed $got, expected 7"
for m in junk nopad badpad; do
  AM="$TMP_DIR/ar_$m"
  mkdir -p "$AM"
  if [ "$(ar_edit "$OC/liblpx.a" "$AM/liblpx.a" "$m")" = ok ]; then
    expect_bypass "s5_ar_$m" "$AM" any
  else
    echo "  (skip ar_$m: the archiver padded the last member to an even size)"
  fi
done

# --- 5c. an empty directory is no unreadable one ---------------------------------
EM="$TMP_DIR/empty"
mkdir -p "$EM"
build s5c_cold "$EM:$L1"
expect_bin_state s5c_cold MISS
build s5c_warm "$EM:$L1"
expect_bin s5c_warm HIT 7
run_test s5c_test "$EM:$L1"
expect_test s5c_test MISS passed

# --- 5b. a symlinked entry and its `../lib` sibling ------------------------------
# `$SL/lib -> $SL/real/entry`: the driver's `$SL/lib/../lib` is
# `$SL/real/lib`, never `$SL/lib` itself (a lexical `..` fold would reuse the
# entry's archive hash for the sibling and miss an edit there).
SL="$TMP_DIR/symlinked"
mk_lib "$SL/real/entry" 7
mk_lib "$SL/real/lib" 8
ln -s "$SL/real/entry" "$SL/lib"
build s5b_cold "$SL/lib"
mk_lib "$SL/real/lib" 9
build s5b_edit "$SL/lib"
expect_bin_state s5b_edit MISS
got="$("$TMP_DIR/s5b_edit.bin")"
case "$got" in
  7 | 9) ;;
  *) fail "s5b_edit: binary printed $got, expected 7 or 9 (8 is a stale HIT)" ;;
esac

# --- 6. a dynamic library of another name does not matter ----------------------
OT="$TMP_DIR/other"
mkdir -p "$OT"
cp -p "$TMP_DIR/liblpx_s1.a" "$OT/liblpx.a"
printf '#include <stdint.h>\nint64_t other_val(void) { return 1; }\n' > "$TMP_DIR/other.c"
if [ "$OS" = "Darwin" ]; then
  "$CC_BIN" -dynamiclib -o "$OT/libother.dylib" "$TMP_DIR/other.c"
else
  "$CC_BIN" -shared -fPIC -o "$OT/libother.so" "$TMP_DIR/other.c"
fi
# (The archive is the one of scenario 1: its entry still hits.)
build s6 "$OT"
expect_bin s6 HIT 7

# --- 7. direct Apple `ld` ---------------------------------------------------------
if [ "$OS" = "Darwin" ] && [ "$(uname -m)" = "arm64" ]; then
  # A `cc` / `c++` that fails: nothing below may start one.
  NOCC="$TMP_DIR/nocc"
  mkdir -p "$NOCC"
  printf '#!/bin/sh\necho "cc started: $*" >&2\nexit 1\n' > "$NOCC/cc"
  chmod +x "$NOCC/cc"
  cp "$NOCC/cc" "$NOCC/c++"
  # ld_build <tag> <LIBRARY_PATH|-> <app dir>: `-` leaves the variable unset.
  ld_build() {
    (
      cd "$CWD"
      if [ "$2" = - ]; then unset LIBRARY_PATH; else export LIBRARY_PATH="$2"; fi
      unset CC
      PATH="$NOCC:$PATH" PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS" \
        "$PIONC" build -o "$TMP_DIR/$1.bin" "$3" 2>"$TMP_DIR/$1.trace"
    ) || { cat "$TMP_DIR/$1.trace" >&2; fail "$1: build failed"; }
  }

  # 7a. `libs`: each entry form resolves as `cc` resolves it.
  mk_lib "$TMP_DIR/ld a" 71
  mk_lib "$TMP_DIR/ld_b" 72
  mk_lib "$CWD/rel" 73
  mk_lib "$CWD" 74
  printf 'int lpx_val(void);\n#include <stdio.h>\nint main(void) { printf("%%d\\n", lpx_val()); return 0; }\n' > "$TMP_DIR/ref.c"
  "$CC_BIN" -c "$TMP_DIR/ref.c" -o "$TMP_DIR/ref.o"
  n=0
  for lp in "$TMP_DIR/ld a:$TMP_DIR/ld_b" "$TMP_DIR/ld_b:$TMP_DIR/ld a" \
    "$TMP_DIR/missing:$TMP_DIR/ld_b" "$TMP_DIR/ref.c:$TMP_DIR/ld_b" \
    ":$TMP_DIR/ld_b" "$TMP_DIR/ld_b:" "$TMP_DIR/missing::$TMP_DIR/ld_b" ":" \
    "rel:$TMP_DIR/ld_b" "$TMP_DIR/ld_b/../ld a/"; do
    n=$((n + 1))
    (cd "$CWD" && LIBRARY_PATH="$lp" "$CC_BIN" "$TMP_DIR/ref.o" -llpx -o "$TMP_DIR/ref_$n") 2>/dev/null ||
      fail "s7a_$n: cc cannot link with LIBRARY_PATH=$lp"
    want="$("$TMP_DIR/ref_$n")"
    ld_build "s7a_$n" "$lp" "$APP"
    got="$("$TMP_DIR/s7a_$n.bin")"
    [ "$got" = "$want" ] || fail "s7a_$n: LIBRARY_PATH=$lp links $got, cc links $want"
  done
  rm -rf "$CWD/rel" "$CWD/liblpx.a"

  # 7b. no `libs`: one binary, with and without the variable.
  PURE="$TMP_DIR/pure"
  mkdir -p "$PURE/src"
  printf '[package]\nname = "lpx_pure"\nversion = "0.1.0"\n' > "$PURE/pion.toml"
  printf 'fn main(world : World) -> Unit { io_println(world, "pure") }\n' > "$PURE/src/main.pion"
  ld_build s7b_unset - "$PURE"
  grep -q '^\[cas\] bin=lpx_pure MISS ' "$TMP_DIR/s7b_unset.trace" || fail "s7b_unset: expected nativebin MISS"
  for lp in "$TMP_DIR/ld_b" "$TMP_DIR/missing" ":"; do
    ld_build s7b_set "$lp" "$PURE"
    grep -q '^\[cas\] bin=lpx_pure HIT ' "$TMP_DIR/s7b_set.trace" ||
      { cat "$TMP_DIR/s7b_set.trace" >&2; fail "s7b: LIBRARY_PATH=$lp should share the binary built without it"; }
  done
  # The bytes agree too (`PION_CACHE_SALT` makes it link again).
  PION_CACHE_SALT=s7b
  export PION_CACHE_SALT
  ld_build s7b_relink "$TMP_DIR/ld_b" "$PURE"
  unset PION_CACHE_SALT
  grep -q '^\[cas\] bin=lpx_pure MISS ' "$TMP_DIR/s7b_relink.trace" || fail "s7b_relink: expected nativebin MISS"
  cmp "$TMP_DIR/s7b_unset.bin" "$TMP_DIR/s7b_relink.bin" ||
    fail "s7b: the binary linked under LIBRARY_PATH differs from the one linked without it"

  # 7c. a `libSystem` there, archive, dylib or stub, shadows nothing (and is
  # never cached: the scan refuses the directory).
  for k in a dylib tbd; do
    SY="$TMP_DIR/sys_$k"
    mk_lib "$SY" 7
    case "$k" in
      a) cp "$SY/liblpx.a" "$SY/libSystem.a" ;;
      dylib) "$CC_BIN" -dynamiclib -o "$SY/libSystem.dylib" "$TMP_DIR/lpx_src.c" ;;
      tbd) printf 'not a stub\n' > "$SY/libSystem.tbd" ;;
    esac
    ld_build "s7c_pure_$k" "$SY" "$PURE"
    [ "$("$TMP_DIR/s7c_pure_$k.bin")" = pure ] || fail "s7c_pure_$k: wrong output"
    ld_build "s7c_$k" "$SY" "$APP"
    [ "$("$TMP_DIR/s7c_$k.bin")" = 7 ] || fail "s7c_$k: wrong output"
    grep -q '^\[cas\] bin=.* HIT ' "$TMP_DIR/s7c_pure_$k.trace" "$TMP_DIR/s7c_$k.trace" &&
      fail "s7c_$k: expected the nativebin cache bypassed"
  done

  # 7d. `__builtin_available` calls into the compiler runtime, which `cc` adds.
  AV="$TMP_DIR/avail"
  mkdir -p "$AV"
  printf '#include <stdint.h>\nint64_t lpx_val(void) { if (__builtin_available(macOS 11.3, *)) return 75; return 0; }\n' > "$TMP_DIR/lpx_av.c"
  "$CC_BIN" -mmacosx-version-min=11.0 -c "$TMP_DIR/lpx_av.c" -o "$TMP_DIR/lpx_av.o"
  nm -u "$TMP_DIR/lpx_av.o" | grep -q isPlatformVersionAtLeast || fail "s7d: the archive should need the compiler runtime"
  ar rcs "$AV/liblpx.a" "$TMP_DIR/lpx_av.o"
  ld_build s7d "$AV" "$APP"
  [ "$("$TMP_DIR/s7d.bin")" = 75 ] || fail "s7d: wrong output"
  # The same from `c_sources`, with and without `LIBRARY_PATH`: here `cc`
  # compiles, and still fails when asked to link.
  printf '#!/bin/sh\ncase " $* " in *" -c "* | " --version ") exec "%s" "$@" ;; esac\necho "cc started: $*" >&2\nexit 1\n' \
    "$(command -v "$CC_BIN")" > "$NOCC/cc"
  AVC="$TMP_DIR/avail_c"
  mkdir -p "$AVC/src"
  cp "$TMP_DIR/lpx_av.c" "$AVC/av.c"
  cp "$APP/src/main.pion" "$AVC/src/main.pion"
  printf '[package]\nname = "lpx_av"\nversion = "0.1.0"\n\n[link]\nc_sources = ["av.c"]\ncc_flags = ["-mmacosx-version-min=11.0"]\n' > "$AVC/pion.toml"
  for lp in - "$TMP_DIR/missing"; do
    ld_build s7d_c "$lp" "$AVC"
    [ "$("$TMP_DIR/s7d_c.bin")" = 75 ] || fail "s7d: wrong output from c_sources (LIBRARY_PATH=$lp)"
  done
  echo "  (7) direct Apple ld: $n entry forms as cc, shared pure binary, libSystem not shadowed, compiler runtime -> OK"
fi

echo "(libpath_bin_cache) LIBRARY_PATH static archives: content-keyed HIT/MISS, cwd entry, order, fail-closed bypasses -> OK"
