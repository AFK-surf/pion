#!/bin/sh
# `[prebuilt.<name>.<target>]` of a library, `[link.dep.<pkg>] prebuilt` of a
# program. No network but a server of its own.
#   1. Who takes effect: nothing written / `default` declared / `none` / a name.
#      Not selected: `curl` never runs and the program is the same file.
#   2. `build -o` ships the library beside the program (runs from another
#      directory, a missing or older copy replaced); `run` and `test` use the cached copy
#      and leave the source directory as it was; `build --json` lists it.
#   3. `objects`: only the listed file is linked, nothing is placed.
#      `full` is a `.tar.xz`, for which no `xz` ever runs.
#   4. Errors: no such name (`check` says so too), no such package, no package
#      for the target, --offline, no curl, a dead address, a wrong checksum, a
#      missing `objects` path, an archive that leaves its directory, has no end
#      or is cut off or damaged inside, a library without a usable name inside,
#      a file of the user or of another program in the way. What a library
#      selects does not count.
#      A server on this machine plays the network: cut short, busy, going on or
#      not, for good; `PION_PREBUILT_MIRROR` leads to it (not on Windows).
#   5. Two builds at once download once; `cache prune` keeps what a running
#      program uses and removes it afterwards, a download removes old ones;
#      `fetch` fills the cache, for each member of a workspace.
#   6. A `git` library with a prebuilt needs `[native] allow_deps` (not on
#      Windows, whose CI has no `git`).
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /* | [A-Za-z]:/*) ;;
  */*) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"

fail() {
  echo "FAIL (prebuilt): $*" >&2
  exit 1
}
CR="$(printf '\r')"
UNAME_S="$(uname -s)"
has() { # <text> <what> <needle>...; Windows ends its lines with CR LF
  _t="$1"; _w=$2; shift 2
  while :; do
    case "$_t" in
      *"$CR"*) _t="${_t%%"$CR"*}${_t#*"$CR"}" ;;
      *) break ;;
    esac
  done
  for _n in "$@"; do
    case "$_t" in *"$_n"*) ;; *) fail "$_w: no \`$_n\` in: $_t" ;; esac
  done
}

echo "=== E2E: prebuilt native libraries ==="
HOST="$("$PIONC" --version | sed -n 's/^pionc [^(]*(\([a-z0-9_]*\),.*/\1/p' | head -n 1)"
[ -n "$HOST" ] || fail "could not read the host target from pionc --version"
CC="${CC:-cc}"
WIN=0
URL="file://$TMP_DIR"
W="$TMP_DIR/w"
mkdir -p "$W/zl/src" "$W/zl/csrc" "$W/app/src" "$W/mid/src" "$W/fake" "$W/none"

# --- the packages: `full` (dynamic, value 7) and `stat` (one .a, value 9) ---
P="$W/pk"
mkdir -p "$P/include" "$P/lib"
mkdir -p "$P/licenses/more"
echo "the licence" > "$P/licenses/Z.txt"
echo "where the source is" > "$P/licenses/more/SOURCE.txt"
wf > "$W/z.c" <<'EOF'
#if defined(_WIN32)
__declspec(dllexport)
#endif
int zv(void) { return VAL; }
EOF
printf 'int zv(void);\n#define ZV_BASE 1000\n' > "$P/include/zv.h"
case "$UNAME_S" in
  Darwin)
    SHIP=libzv.1.dylib
    $CC -shared -DVAL=7 -install_name "@rpath/$SHIP" -o "$P/lib/libzv.1.2.dylib" "$W/z.c"
    ln -s libzv.1.2.dylib "$P/lib/$SHIP"
    ln -s "$SHIP" "$P/lib/libzv.dylib"
    ;;
  MINGW* | MSYS* | CYGWIN*)
    WIN=1
    SHIP=zv.dll
    URL="file:///$(cygpath -m "$TMP_DIR")"
    $CC -shared -DVAL=7 -o "$P/lib/zv.dll" "$W/z.c" -fuse-ld=lld -Wl,-implib:"$(cygpath -m "$P/lib/zv.lib")" 2> "$W/dll.log" ||
      $CC -shared -DVAL=7 -o "$P/lib/zv.dll" "$W/z.c" -Wl,--out-implib,"$P/lib/libzv.dll.a" ||
      { cat "$W/dll.log" >&2; fail "cannot build the fixture DLL"; }
    ;;
  *)
    SHIP=libzv.so.1
    $CC -shared -fPIC -DVAL=7 "-Wl,-soname,$SHIP" -o "$P/lib/libzv.so.1.2" "$W/z.c"
    ln -s libzv.so.1.2 "$P/lib/$SHIP"
    ln -s "$SHIP" "$P/lib/libzv.so"
    ;;
esac
# Archives (full.txz, stat.tgz, flat.tgz) are built in one Python call below.
S="$W/st/zv-1.2"
mkdir -p "$S/include" "$S/licenses"
cp "$P/include/zv.h" "$S/include/"
echo "static licence" > "$S/licenses/Z.txt"
$CC -c -fPIC -DVAL=9 -o "$W/z.o" "$W/z.c" 2> /dev/null || $CC -c -DVAL=9 -o "$W/z.o" "$W/z.c"
(cd "$W" && { ar rcs "$S/libzv.a" z.o 2> /dev/null || llvm-ar rcs "$S/libzv.a" z.o; })
sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    _sh_line="$(sha256sum "$1")"
  else
    _sh_line="$(shasum -a 256 "$1")"
  fi
  printf '%s\n' "${_sh_line%% *}"
}
tar_sha_into() { # <out_var> <archive> <base_dir> <entries...>
  _ts_out="$1"; _ts_arc="$2"; _ts_dir="$3"; shift 3
  _ts_h="$(python3 -S - "$_ts_arc" "$_ts_dir" "$@" <<'PY'
import hashlib, os, sys, tarfile
arc, base, names = sys.argv[1], sys.argv[2], sys.argv[3:]
with tarfile.open(arc, "w:gz") as t:
    for name in names:
        t.add(os.path.join(base, name), arcname=name)
h = hashlib.sha256()
with open(arc, "rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
print(h.hexdigest())
PY
)"
  eval "$_ts_out=\$_ts_h"
}
# Shell-builtin file read / directory checks (avoid MSYS2 forks on Windows).
first_line() { _fl=""; IFS= read -r _fl < "$1" || true; printf '%s\n' "${_fl%$CR}"; }
first_line_eq() { _fl=""; IFS= read -r _fl < "$1" || true; [ "${_fl%$CR}" = "$2" ]; }
count_dir_into() {
  _cd_n=0
  for _cd_f in "$2"/*; do
    [ -e "$_cd_f" ] || [ -L "$_cd_f" ] || continue
    _cd_n=$((_cd_n + 1))
  done
  eval "$1=\$_cd_n"
}
count_match_into() {
  _cm_n=0
  for _cm_f in "$2"/*"$3"*; do
    [ -e "$_cm_f" ] || [ -L "$_cm_f" ] || continue
    _cm_n=$((_cm_n + 1))
  done
  eval "$1=\$_cm_n"
}
count_dir() { count_dir_into _cd_out "$1"; printf '%s\n' "$_cd_out"; }
count_match() { count_match_into _cm_out "$1" "$2"; printf '%s\n' "$_cm_out"; }
dir_names() {
  for _dn_f in "$1"/*; do
    [ -e "$_dn_f" ] || [ -L "$_dn_f" ] || continue
    printf '%s\n' "${_dn_f##*/}"
  done
}
dir_names_into() {
  _dn_out=""
  for _dn_f in "$2"/*; do
    [ -e "$_dn_f" ] || [ -L "$_dn_f" ] || continue
    _dn_out="${_dn_out:+$_dn_out
}${_dn_f##*/}"
  done
  eval "$1=\$_dn_out"
}
sha_into() {
  if command -v sha256sum >/dev/null 2>&1; then
    _sh_line="$(sha256sum "$2")"
  else
    _sh_line="$(shasum -a 256 "$2")"
  fi
  eval "$1=\${_sh_line%% *}"
}
list_tree_into() { # <out_var> <root_dir> <subdirs...> (pure shell, no find/sort, non-recursive)
  _lt_var="$1"; _lt_root="$2"; shift 2
  _lt_nl='
'
  _lt_out=""
  _lt_q=""
  for _lt_s in "$@"; do
    _lt_q="${_lt_q:+$_lt_q$_lt_nl}$_lt_root/$_lt_s"
  done
  while [ -n "$_lt_q" ]; do
    _lt_d="${_lt_q%%"$_lt_nl"*}"
    if [ "$_lt_d" = "$_lt_q" ]; then _lt_q=""; else _lt_q="${_lt_q#*"$_lt_nl"}"; fi
    _lt_out="${_lt_out:+$_lt_out$_lt_nl}${_lt_d#"$_lt_root"/}"
    for _lt_e in "$_lt_d"/* "$_lt_d"/.[!.]* "$_lt_d"/..?*; do
      [ -e "$_lt_e" ] || [ -L "$_lt_e" ] || continue
      if [ -d "$_lt_e" ] && [ ! -L "$_lt_e" ]; then
        _lt_q="${_lt_q:+$_lt_q$_lt_nl}$_lt_e"
      else
        _lt_out="${_lt_out:+$_lt_out$_lt_nl}${_lt_e#"$_lt_root"/}"
      fi
    done
  done
  eval "$_lt_var=\$_lt_out"
}
file_is() { cmp -s "$1" "$2"; }
_init_shas="$(python3 -S - "$TMP_DIR" "$P" "$W/st" "$S" <<'PY'
import hashlib, lzma, os, sys, tarfile
tmp, p_dir, st_dir, s_dir = sys.argv[1:5]
def pack(arc, base, names):
    with tarfile.open(arc, "w:" + arc[-2:]) as t:
        for name in names:
            t.add(os.path.join(base, name), arcname=name)
    h = hashlib.sha256()
    with open(arc, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()
print(pack(os.path.join(tmp, "full.txz"), p_dir, ["include", "lib", "licenses"]))
print(pack(os.path.join(tmp, "stat.tgz"), st_dir, ["zv-1.2"]))
print(pack(os.path.join(tmp, "flat.tgz"), s_dir, ["libzv.a"]))
def write(name, data):
    with open(os.path.join(tmp, name), "wb") as f:
        f.write(data)
# Half of it, and the whole with one bit of the checksum behind its only block
# changed: the index follows, as long as the footer says.
with open(os.path.join(tmp, "full.txz"), "rb") as f:
    xz = f.read()
half = xz[:len(xz) // 2]
write("half.txz", half)
at = len(xz) - 13 - (int.from_bytes(xz[-8:-4], "little") + 1) * 4
sum_bad = xz[:at] + bytes([xz[at] ^ 1]) + xz[at + 1:]
write("sum.txz", sum_bad)
write("x86.txz", lzma.compress(lzma.decompress(xz), filters=[{"id": lzma.FILTER_X86}, {"id": lzma.FILTER_LZMA2}]))
print(hashlib.sha256(half).hexdigest())
print(hashlib.sha256(sum_bad).hexdigest())
PY
)"
{ IFS= read -r FULL; IFS= read -r STAT; IFS= read -r FLAT; IFS= read -r HALF_SHA; IFS= read -r SUM_SHA; } <<EOF
$_init_shas
EOF
FULL="${FULL%$CR}"; STAT="${STAT%$CR}"; FLAT="${FLAT%$CR}"; HALF_SHA="${HALF_SHA%$CR}"; SUM_SHA="${SUM_SHA%$CR}"

# --- zl: its own bundled copy (value 1) unless a prebuilt is linked ---
lib_toml() { # <prebuilt sections>: zl's manifest
  wf > "$W/zl/pion.toml" <<EOF
[package]
name = "zl"
version = "0.1.0"

[link]
c_sources = ["csrc/b.c"]
$1
EOF
}
section() { # <name> <target> <file> <sha256> [objects]
  printf '\n[prebuilt.%s.%s]\nurl = "%s/%s"\nsha256 = "%s"\n' "$1" "$2" "$URL" "$3" "$4"
  [ $# -lt 5 ] || printf 'objects = ["%s"]\n' "$5"
}
section_into() { # <var> <name> <target> <file> <sha256> [objects]
  _sec_var=$1; shift
  _sec_val="
[prebuilt.$1.$2]
url = \"$URL/$3\"
sha256 = \"$4\""
  [ $# -lt 5 ] || _sec_val="${_sec_val}
objects = [\"$5\"]"
  eval "$_sec_var=\$_sec_val"
}
app_toml() { # <extra lines>
  wf > "$W/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
zl = { path = "../zl" }
$1
EOF
}
choose() { app_toml "
[link.dep.zl]
prebuilt = \"$1\""; }
wf > "$W/zl/csrc/b.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#if __has_include(<zv.h>)
#include <zv.h>
int64_t zl_value(void) { return ZV_BASE + zv(); }
#else
int64_t zl_value(void) { return 1; }
#endif
/* ZL_READY, ZL_GO: two named pipes; says it runs, then waits to go on. */
void zl_wait(void) {
  const char *ready = getenv("ZL_READY");
  const char *go = getenv("ZL_GO");
  FILE *f;
  if (ready == NULL || go == NULL) return;
  if ((f = fopen(ready, "w")) == NULL) return;
  fputs("ready\n", f);
  fclose(f);
  if ((f = fopen(go, "r")) == NULL) return;
  fgetc(f);
  fclose(f);
}
EOF
wf > "$W/zl/src/lib.pion" <<'EOF'
extern "C" fn zl_value() -> Int64
extern "C" fn zl_wait() -> Unit
pub fn value() -> Int64 { unsafe { zl_value() } }
pub fn wait() -> Unit { unsafe { zl_wait() } }
EOF
wf > "$W/app/src/main.pion" <<'EOF'
import "zl"
fn main(world : World) -> Unit {
  zl::wait()
  io_println(world, zl::value().to_string())
}
EOF
wf > "$W/app/src/app_test.pion" <<'EOF'
import "zl"
test "value" { debug_assert(zl::value() > 1000L, "the prebuilt is linked") }
bench "value" { let _ = zl::value() }
EOF

# `curl` that fails when it is run at all (Windows runs only curl.exe).
printf '#!/bin/sh\necho called >> "%s/curl.log"\nexit 99\n' "$W" > "$W/fake/curl"
chmod +x "$W/fake/curl"
nocurl() { PATH="$W/fake:$PATH" "$@"; }
mkdir -p "$W/noxz"
printf '#!/bin/sh\necho called >> "%s/xz.log"\nexit 99\n' "$W" > "$W/noxz/xz"
chmod +x "$W/noxz/xz"

out() { nocurl "$PIONC" build --no-provenance "$W/app" -o "$W/out/$1/app" > "$W/log" 2>&1 || { cat "$W/log" >&2; fail "build $1"; }; }

FIX_DIR="$TMP_DIR"
pb_copy_tree() {
  rm -rf "$2"
  cp -cR "$1" "$2" 2>/dev/null && return 0
  rm -rf "$2"
  cp -R --reflink=auto "$1" "$2" 2>/dev/null && return 0
  rm -rf "$2"
  cp -R "$1" "$2"
}
setup_half() {
  if [ "$TMP_DIR" = "$FIX_DIR" ]; then
    TMP_DIR="$FIX_DIR/half_$1"
    mkdir -p "$TMP_DIR/cas"
    export PION_CACHE_DIR="$TMP_DIR/cas"
  fi
  mkdir -p "$TMP_DIR"
  W="$TMP_DIR/w"
  P="$W/pk"
  S="$W/st/zv-1.2"
  pb_copy_tree "$FIX_DIR/w" "$W"
  cp "$FIX_DIR/full.txz" "$FIX_DIR/stat.tgz" "$FIX_DIR/flat.tgz" "$FIX_DIR/half.txz" "$FIX_DIR/sum.txz" "$FIX_DIR/x86.txz" "$TMP_DIR/"
  if [ "$WIN" = 1 ]; then
    URL="file:///$(cygpath -m "$TMP_DIR")"
  else
    URL="file://$TMP_DIR"
  fi
  printf '#!/bin/sh\necho called >> "%s/curl.log"\nexit 99\n' "$W" > "$W/fake/curl"
  chmod +x "$W/fake/curl"
  printf '#!/bin/sh\necho called >> "%s/xz.log"\nexit 99\n' "$W" > "$W/noxz/xz"
  chmod +x "$W/noxz/xz"
  LIBS='libs = ["zv"]'
}
bad() { # <what> <needle>...: the build fails and says so
  _w=$1; shift
  if err="$("$PIONC" build "$W/app" -o "$W/out/bad/app" 2>&1)"; then fail "$_w: built"; fi
  has "$err" "$_w" "$@"
}

prebuilt_core_1() (
  setup_half core1
echo "[1/6] who takes effect"
app_toml ""
lib_toml ""
out plain
[ "$("$W/out/plain/app")" = 1 ] || fail "plain build"
# The section alone changes nothing.
section_into _s_full full "$HOST" full.txz "$FULL"
lib_toml "$_s_full"
out section
same_linked_image "$W/out/plain/app" "$W/out/section/app" || fail "an unselected prebuilt changed the program"
dir_names_into _dn_sec "$W/out/section"
dir_names_into _dn_pln "$W/out/plain"
[ "$_dn_sec" = "$_dn_pln" ] || fail "an unselected prebuilt placed files"
choose none
section_into _s_def default "$HOST" full.txz "$FULL"
lib_toml "$_s_def"
out none
same_linked_image "$W/out/plain/app" "$W/out/none/app" || fail "prebuilt = \"none\" changed the program"
app_toml ""
nocurl "$PIONC" check "$W/app" > /dev/null || fail "check"
[ ! -e "$W/curl.log" ] || fail "curl ran without a selected prebuilt"
[ ! -d "$PION_CACHE_DIR/prebuilt" ] || fail "an unselected prebuilt reached the cache"
LIBS='libs = ["zv"]'
# The header comes from the sources: the archive of `flat` has none.
section_into _s_def default "$HOST" full.txz "$FULL"
section_into _s_flat flat "$HOST" flat.tgz "$FLAT" libzv.a
lib_toml "$LIBS
cc_flags = [\"-I../pk/include\"]
$_s_def
$_s_flat"
# The first download: the user's options for `tar` do not reach it, and nobody
# asks for `xz`.
[ "$(PATH="$W/noxz:$PATH" TAR_OPTIONS=--strip-components=1 TAR_READER_OPTIONS=hdrcharset=nosuch "$PIONC" run "$W/app" 2> "$W/log")" = 1007 ] || { cat "$W/log" >&2; fail "\`default\` is not used by itself, or TAR_OPTIONS or TAR_READER_OPTIONS counts, or a .tar.xz takes \`xz\`"; }
[ ! -e "$W/xz.log" ] || fail "a .tar.xz went to \`xz\`"
app_toml "
[link.dep.zl]
prebuilt = \"none\"
[link.dep.zl.$HOST]
prebuilt = \"flat\""
[ "$("$PIONC" run "$W/app" 2> "$W/log")" = 1009 ] || { cat "$W/log" >&2; fail "the exact target does not win over the plain section, or an archive of one file"; }
)

prebuilt_core_2() (
  setup_half core2
echo "[2/6] build, run and test"
section_into _s_full full "$HOST" full.txz "$FULL"
lib_toml "$LIBS
$_s_full"
choose full
list_tree_into before "$W" app zl
[ "$("$PIONC" run "$W/app" 2> /dev/null)" = 1007 ] || fail "run"
"$PIONC" test "$W/app" > "$W/log" 2>&1 || { cat "$W/log" >&2; fail "test"; }
"$PIONC" bench --iters 1 --samples 1 "$W/app" > "$W/log" 2>&1 || { cat "$W/log" >&2; fail "bench"; }
list_tree_into after "$W" app zl
[ "$after" = "$before" ] || fail "run / test wrote into a source directory"
"$PIONC" build "$W/app" -o "$W/out/ship/app" 2> /dev/null || fail "build -o"
mv "$W/out/ship" "$W/out/moved"
mv "$PION_CACHE_DIR" "$PION_CACHE_DIR.away"
[ "$("$W/out/moved/app")" = 1007 ] || fail "the program does not run from another directory without the cache"
mv "$PION_CACHE_DIR.away" "$PION_CACHE_DIR"
count_match_into _cm_zv "$W/out/moved" zv
[ "$_cm_zv" = 1 ] || fail "placed files: $(dir_names "$W/out/moved")"
first_line_eq "$W/out/moved/licenses/zl/Z.txt" "the licence" &&
  first_line_eq "$W/out/moved/licenses/zl/more/SOURCE.txt" "where the source is" || fail "the licences are not beside the program"
# One archive, first for its static library, then for the dynamic one.
mkdir -p "$W/both"
cp -R "$P/include" "$P/lib" "$P/licenses" "$W/both/"
(cd "$W/both/lib" && { ar rcs libzv.a "$W/z.o" 2> /dev/null || llvm-ar rcs libzv.a "$W/z.o"; })
tar_sha_into BOTH "$TMP_DIR/both.tgz" "$W/both" include lib licenses
section_into _s_still still "$HOST" both.tgz "$BOTH" lib/libzv.a
section_into _s_mov moving "$HOST" both.tgz "$BOTH"
lib_toml "$LIBS
$_s_still
$_s_mov"
T="$W/out/turn"
turn() { "$PIONC" build "$W/app" -o "${2:-$T}/app" 2> "$W/log" || { cat "$W/log" >&2; fail "$1"; }; }
# Unchanged files are told by their state (0: also those just written).
export PION_TEST_STAT_RACY_MS=0
for n in still moving; do
  choose $n
  turn "one archive, $n"
done
[ -f "$T/$SHIP" ] && [ "$("$T/app")" = 1007 ] || fail "the library is not beside the program after a change from \`objects\`"
[ $WIN = 1 ] || ls "$PION_CACHE_DIR/hstat" | grep -q '^prebuilt-' || fail "the state of the placed files is not kept"
# One changed after it was placed, as `codesign` does, stays while the library
# is the same (the second time by the kept state), and once it is another.
if [ "$UNAME_S" = Darwin ]; then
  codesign -f -s - -i com.example.changed "$T/$SHIP" 2> "$W/log" || { cat "$W/log" >&2; fail "codesign of the library"; }
else
  printf x >> "$T/$SHIP"
fi
cp "$T/$SHIP" "$W/mine.keep"
! file_is "$T/$SHIP" "$P/lib/$SHIP" || fail "the placed library was not changed"
rm "$T/licenses/zl/Z.txt"
for i in 1 2; do
  turn "a changed library, build $i"
  file_is "$T/$SHIP" "$W/mine.keep" || fail "a changed library was replaced, build $i"
done
[ -f "$T/licenses/zl/Z.txt" ] || fail "a missing copy was not replaced"
# The next version replaces what the last build placed, but not that one.
cp -R "$W/both" "$W/next"
printf next >> "$W/next/lib/$SHIP"
echo "the next licence" > "$W/next/licenses/Z.txt"
tar_sha_into NEXT_SHA "$TMP_DIR/next.tgz" "$W/next" include lib licenses
section_into _s_mov_next moving "$HOST" next.tgz "$NEXT_SHA"
lib_toml "$LIBS
$_s_mov_next"
if err="$("$PIONC" build "$W/app" -o "$T/app" 2>&1)"; then fail "another library over a changed one: built"; fi
has "$err" "another library over a changed one" 'error[E_PREBUILT_FETCH]' "$SHIP" "changed since"
file_is "$T/$SHIP" "$W/mine.keep" || fail "a changed library was replaced by another"
rm "$T/$SHIP"
# The directory by another name is the same one.
A="$T"
[ $WIN = 1 ] || { A="$W/out/alias"; ln -s turn "$A"; }
turn "the next version" "$A"
first_line_eq "$T/licenses/zl/Z.txt" "the next licence" && file_is "$T/$SHIP" "$W/next/lib/$SHIP" || fail "the next version was not placed"
# Another program there with another version: the first one keeps its own, also
# when it was gone while the other was built, and nothing had to be copied for it.
rm "$T/app"
"$PIONC" build "$W/app" -o "$T/other" 2> "$W/log" || { cat "$W/log" >&2; fail "a second program with the same library"; }
turn "the first program again"
section_into _s_mov moving "$HOST" both.tgz "$BOTH"
lib_toml "$LIBS
$_s_mov"
other() { # <what> <needle>...: the second program with another version is an error
  _o=$1; shift
  if err="$("$PIONC" build "$W/app" -o "$T/other" 2>&1)"; then fail "$_o: built"; fi
  has "$err" "$_o" "$SHIP" "$@"
  file_is "$T/$SHIP" "$W/next/lib/$SHIP" || fail "$_o: the library was replaced"
}
other "two versions for two programs in one directory" 'error[E_PREBUILT_SELECT]' "another directory"
# Also when the same cache is written another way.
export PION_CACHE_DIR="$PION_CACHE_DIR/"
other "two versions, the cache written another way" 'error[E_PREBUILT_SELECT]' "another directory"
export PION_CACHE_DIR="${PION_CACHE_DIR%/}"
# Also while the library is not there: the first program still needs its own.
rm "$T/$SHIP"
if err="$("$PIONC" build "$W/app" -o "$T/other" 2>&1)"; then fail "another version for a missing library: built"; fi
has "$err" "another version for a missing library" 'error[E_PREBUILT_SELECT]' "$SHIP"
[ ! -e "$T/$SHIP" ] || fail "another version for a missing library: placed"
cp "$W/next/lib/$SHIP" "$T/$SHIP"
# A record cut short is none.
for f in "$PION_CACHE_DIR"/hstat/placed-*.tsv; do
  IFS= read -r line < "$f"
  printf '%s\n' "$line" > "$f"
done
other "a record cut short" 'error[E_PREBUILT_FETCH]' "did not put there"
# A link that fails leaves the library, which the program there still uses.
V="$W/out/fail"
turn "the first version" "$V"
cp "$V/$SHIP" "$W/old_v.keep"
NEXT="$LIBS
$(section moving "$HOST" next.tgz "$NEXT_SHA")"
lib_toml "$NEXT"
app_toml '
[link]
libs = ["zv_nosuch"]
[link.dep.zl]
prebuilt = "moving"'
if err="$("$PIONC" build "$W/app" -o "$V/app" 2>&1)"; then fail "a link without a library: built"; fi
has "$err" "a link without a library" zv_nosuch
file_is "$V/$SHIP" "$W/old_v.keep" && first_line_eq "$V/licenses/zl/Z.txt" "the licence" || fail "a failed link replaced the library"
# A program that no longer uses it is not in the way of another version.
section_into _s_mov moving "$HOST" both.tgz "$BOTH"
lib_toml "$LIBS
$_s_mov"
choose moving
"$PIONC" build "$W/app" -o "$V/other" 2> "$W/log" || { cat "$W/log" >&2; fail "a second program there"; }
choose none
lib_toml ""
"$PIONC" build "$W/app" -o "$V/other" 2> "$W/log" || { cat "$W/log" >&2; fail "a second program, now without"; }
choose moving
lib_toml "$NEXT"
turn "another version once the second program has none" "$V"
file_is "$V/$SHIP" "$W/next/lib/$SHIP" || fail "another version once the second program has none: not placed"
# A record says who expects which version, not what is there. `stuck` lets no
# file be written into the licences, so that a build fails after its link; the
# library, which comes first, is then placed.
if [ $WIN = 0 ] && [ "$(id -u)" != 0 ]; then
  FIRST="$LIBS
$(section moving "$HOST" both.tgz "$BOTH")"
  V="$W/out/half"
  build() { "$PIONC" build "$W/app" -o "$V/$2" 2> "$W/log" || { cat "$W/log" >&2; fail "$1"; }; }
  refuse() { # <what> <output> <needle>...
    _r=$1; _o=$2; shift 2
    if err="$("$PIONC" build "$W/app" -o "$V/$_o" 2>&1)"; then fail "$_r: built"; fi
    has "$err" "$_r" "$@"
  }
  stuck() { # <what> <output>
    rm -f "$V/licenses/zl/Z.txt"
    chmod 555 "$V/licenses/zl"
    refuse "$1" "$2" 'error[E_PREBUILT_FETCH]' Z.txt
    chmod 755 "$V/licenses/zl"
  }
  is() { [ "$(sha "$V/$SHIP")" = "$1" ] || fail "$2: the library is another"; } # <sha> <what>
  OLD="$(sha "$W/old_v.keep")"
  N="$(sha "$W/next/lib/$SHIP")"
  # The same licences: only the library is in the way.
  cp "$W/both/licenses/Z.txt" "$W/next/licenses/"
  tar -czf "$TMP_DIR/only.tgz" -C "$W/next" include lib licenses
  NEXT="$LIBS
$(section moving "$HOST" only.tgz "$(sha "$TMP_DIR/only.tgz")")"
  # A program without it uses it again once it is linked, also when a copy fails.
  lib_toml "$FIRST"
  build "a program" other
  choose none
  lib_toml ""
  build "the program without it" other
  choose moving
  lib_toml "$FIRST"
  stuck "a copy that fails" other
  lib_toml "$NEXT"
  refuse "another version after a copy that failed" app 'error[E_PREBUILT_SELECT]' "$V/other" "$SHIP"
  is "$OLD" "another version after a copy that failed"
  # To the next version, cut short before the library was replaced, and back.
  M="$(grep -l "$V/other" "$PION_CACHE_DIR"/hstat/placed-*.tsv | while read -r f; do ! grep -q "$OLD" "$f" || echo "$f"; done)"
  [ -f "$M" ] || fail "no record of the library"
  U="$(sed -n 3p "$M")"
  printf '%s\n%s\n%s\n' "$N" "$OLD" "$U" > "$M"
  lib_toml "$FIRST"
  build "back to the first version" other
  lib_toml "$NEXT"
  refuse "another version once it is back" app 'error[E_PREBUILT_SELECT]' "$V/other"
  is "$OLD" "another version once it is back"
  # Cut short again, and the library there was changed: neither version.
  printf '%s\n%s\n%s\n' "$N" "$OLD" "$U" > "$M"
  printf x >> "$V/$SHIP"
  refuse "a changed library after a copy that failed" other 'error[E_PREBUILT_FETCH]' "$SHIP" "changed since"
  # The user's own file, put there while the program is linked.
  cp "$P/lib/$SHIP" "$V/$SHIP"
  lib_toml "$FIRST"
  build "the first version again" other
  lib_toml "$NEXT"
  app_toml '
[link]
flags = ["-Wl,-zv-swap"]
[link.dep.zl]
prebuilt = "moving"'
  mkdir -p "$W/swap"
  printf '#!/bin/sh\nfor a; do shift; case $a in -Wl,-zv-swap) echo mine > "$ZV_SWAP" ;; *) set -- "$@" "$a" ;; esac; done\nexec %s "$@"\n' "$(command -v "${CC%% *}")" > "$W/swap/cc"
  chmod +x "$W/swap/cc"
  # Once in the place of the one before, once where there was none.
  for i in 1 2; do
    if err="$(CC="$W/swap/cc" ZV_SWAP="$V/$SHIP" "$PIONC" build "$W/app" -o "$V/other" 2>&1)"; then fail "a file put there during link $i: built"; fi
    has "$err" "a file put there during link $i" 'error[E_PREBUILT_FETCH]' "$SHIP" "did not put there"
    [ "$(cat "$V/$SHIP")" = mine ] || fail "a file put there during link $i was replaced"
    rm "$V/$SHIP"
    lib_toml "$FIRST"
  done
  choose moving
  # A file that cannot be read is the user's: where pionc placed none, in the
  # place of the one it placed, and when another version is to go there.
  V="$W/out/unread"
  mkdir "$V"
  for i in 1 2 3; do
    [ $i = 1 ] || build "a program before unreadable file $i" other
    rm -f "$V/$SHIP"
    echo mine > "$V/$SHIP"
    chmod 000 "$V/$SHIP"
    [ $i != 3 ] || lib_toml "$NEXT"
    refuse "unreadable file $i" other 'error[E_PREBUILT_FETCH]' "$SHIP" "did not put there"
    chmod 600 "$V/$SHIP"
    [ "$(cat "$V/$SHIP")" = mine ] || fail "unreadable file $i was replaced"
    rm "$V/$SHIP"
  done
  lib_toml "$FIRST"
fi
unset PION_TEST_STAT_RACY_MS
section_into _s_full full "$HOST" full.txz "$FULL"
lib_toml "$LIBS
$_s_full"
choose full
mkdir -p "$W/out/js"
echo '[{"package":"old"}]' > "$W/out/js/app-$HOST.prebuilt.json"
json="$("$PIONC" build --json "$W/app" -o "$W/out/js/app" 2> /dev/null)" || fail "build --json: $json"
has "$json" "build --json" '"prebuilt":[{"package":"zl","name":"full","kind":"prebuilt binary"' "\"sha256\":\"$FULL\"" "$SHIP\"," 'Z.txt"' 'SOURCE.txt"]'
count_dir_into _cd_js "$W/out/js"
[ "$_cd_js" = 3 ] || fail "build --json left files: $(dir_names "$W/out/js")"

if [ "$UNAME_S" = Darwin ]; then
  # In a bundle: code beside the program, the licences in the resources.
  B="$W/out/T.app/Contents"
  mkdir -p "$B/MacOS"
  printf '<plist version="1.0"><dict><key>CFBundleExecutable</key><string>app</string><key>CFBundleIdentifier</key><string>com.example.t</string></dict></plist>\n' > "$B/Info.plist"
  "$PIONC" build "$W/app" -o "$B/MacOS/app" 2> "$W/log" || { cat "$W/log" >&2; fail "build into a bundle"; }
  [ -f "$B/Resources/licenses/zl/more/SOURCE.txt" ] && [ "$(ls "$B/MacOS")" = "app
$SHIP" ] || fail "bundle: $(find "$B")"
  codesign -f -s - "$W/out/T.app" 2> "$W/log" && codesign --verify --strict "$W/out/T.app" 2>> "$W/log" || { cat "$W/log" >&2; fail "codesign"; }
  [ "$("$B/MacOS/app")" = 1007 ] || fail "the signed bundle does not run"
fi
)

prebuilt_core_356() (
  setup_half core356
echo "[3/6] objects"
section_into _s_stat stat "$HOST" stat.tgz "$STAT" zv-1.2/libzv.a
lib_toml "$LIBS
$_s_stat"
choose stat
"$PIONC" build "$W/app" -o "$W/out/obj/app" 2> /dev/null || fail "objects"
[ "$("$W/out/obj/app")" = 1009 ] || fail "objects: value"
count_match_into _cm_obj "$W/out/obj" zv
[ "$_cm_obj" = 0 ] || fail "objects placed a file"
first_line_eq "$W/out/obj/licenses/zl/Z.txt" "static licence" || fail "objects: the licence is not beside the program"
# Another package under the same address: only `sha256` changes in the library.
# (With a dynamic library every test runs each time, as with any other.)
"$PIONC" test --write-reach "$W/reach" "$W/app" > "$W/log" 2>&1 || { cat "$W/log" >&2; fail "test --write-reach"; }
affected() { "$PIONC" test --json --affected-from "$W/reach" "$W/app" 2> /dev/null || fail "test --affected-from"; }
has "$(affected)" "nothing changed" '"passed":0'
cp "$TMP_DIR/stat.tgz" "$TMP_DIR/keep.tgz"
$CC -c -fPIC -DVAL=11 -o "$W/z.o" "$W/z.c" 2> /dev/null || $CC -c -DVAL=11 -o "$W/z.o" "$W/z.c"
(cd "$W" && { ar rcs "$S/libzv.a" z.o 2> /dev/null || llvm-ar rcs "$S/libzv.a" z.o; })
tar_sha_into STAT_11 "$TMP_DIR/stat.tgz" "$W/st" zv-1.2
section_into _s_stat11 stat "$HOST" stat.tgz "$STAT_11" zv-1.2/libzv.a
lib_toml "$LIBS
$_s_stat11"
has "$(affected)" "only sha256 changed" '"passed":1'
mv "$TMP_DIR/keep.tgz" "$TMP_DIR/stat.tgz"

echo "[5/6] shared cache"
section_into _s_full full "$HOST" full.txz "$FULL"
lib_toml "$LIBS
$_s_full"
choose full
if [ $WIN = 0 ]; then
  real="$(command -v curl)"
  printf '#!/bin/sh\necho called >> "%s/curl.log"\nexec "%s" "$@"\n' "$W" "$real" > "$W/fake/curl"
  rm -f "$W/curl.log"
  export PION_CACHE_DIR="$TMP_DIR/cas2"
  nocurl "$PIONC" build "$W/app" -o "$W/out/c1/app" > "$W/c1.log" 2>&1 &
  a=$!
  nocurl "$PIONC" build "$W/app" -o "$W/out/c2/app" > "$W/c2.log" 2>&1 || { cat "$W/c2.log" >&2; fail "concurrent build 2"; }
  wait $a || { cat "$W/c1.log" >&2; fail "concurrent build 1"; }
  [ "$("$W/out/c1/app")$("$W/out/c2/app")" = 10071007 ] || fail "concurrent builds"
  [ "$(wc -l < "$W/curl.log" | tr -d ' ')" = 1 ] || fail "two builds at once downloaded twice"
  mkfifo "$W/ready" "$W/go"
  # Open for both, so that no side waits for one that is gone.
  exec 8<> "$W/ready" 9<> "$W/go"
  {
    rc=0
    ZL_READY="$W/ready" ZL_GO="$W/go" "$PIONC" run "$W/app" > "$W/run.log" 2>&1 || rc=$?
    echo ended >&8
    exit $rc
  } &
  a=$!
  read -r said <&8
  [ "$said" = ready ] || { cat "$W/run.log" >&2; fail "run ended early"; }
  PION_CACHE_MAX_KB=1 "$PIONC" cache prune > /dev/null || fail "prune"
  [ -d "$PION_CACHE_DIR/prebuilt/$FULL/lib" ] || fail "cache prune removed the package of a running program"
  echo go >&9
  wait $a || { cat "$W/run.log" >&2; fail "run after prune"; }
  exec 8>&- 9>&-
  grep -q 1007 "$W/run.log" || fail "run after prune: value"
  # A download makes room; a build without one removes nothing.
  export PION_CACHE_MAX_KB=1
  "$PIONC" build "$W/app" -o "$W/out/room/app" 2> /dev/null || fail "build over the budget"
  [ -d "$PION_CACHE_DIR/prebuilt/$FULL" ] || fail "a build without a download emptied the cache"
  section_into _s_full full "$HOST" full.txz "$FULL"
  section_into _s_stat stat "$HOST" stat.tgz "$STAT" zv-1.2/libzv.a
  lib_toml "$LIBS
$_s_full
$_s_stat"
  choose stat
  "$PIONC" build "$W/app" -o "$W/out/room/app" 2> /dev/null || fail "build with a download"
  [ "$(ls "$PION_CACHE_DIR/prebuilt" | grep -c '^[0-9a-f]*$')" = 1 ] && [ -d "$PION_CACHE_DIR/prebuilt/$STAT" ] || fail "a download did not make room: $(ls "$PION_CACHE_DIR/prebuilt")"
  unset PION_CACHE_MAX_KB
  # Members that choose differently, one of them nothing, and none of them wrong.
  "$PIONC" cache clear > /dev/null
  mkdir -p "$W/ws/a/src" "$W/ws/b/src" "$W/ws/c/src"
  printf '[workspace]\nmembers = ["a", "b", "c"]\n' > "$W/ws/pion.toml"
  for m in a:full b:stat c:; do
    n="${m%%:*}"
    {
      printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$n"
      [ -z "${m#*:}" ] || printf '\n[dependencies]\nzl = { path = "../../zl" }\n\n[link.dep.zl]\nprebuilt = "%s"\n' "${m#*:}"
    } > "$W/ws/$n/pion.toml"
    printf 'fn main(world : World) -> Unit { io_println(world, "x") }\n' > "$W/ws/$n/src/main.pion"
  done
  "$PIONC" fetch "$W/ws" > "$W/log" 2>&1 || { cat "$W/log" >&2; fail "fetch in a workspace"; }
  [ -d "$PION_CACHE_DIR/prebuilt/$FULL" ] && [ -d "$PION_CACHE_DIR/prebuilt/$STAT" ] || fail "fetch in a workspace left a member out"
  "$PIONC" cache clear > /dev/null
  "$PIONC" fetch "$W/ws/c" > /dev/null 2>&1 || fail "fetch in a member"
  [ ! -d "$PION_CACHE_DIR/prebuilt/$FULL" ] || fail "fetch in a member took another's"
  section_into _s_full full "$HOST" full.txz "$FULL"
  lib_toml "$LIBS
$_s_full"
  choose full
fi
PION_CACHE_MAX_KB=1 "$PIONC" cache prune > /dev/null || fail "prune"
[ ! -d "$PION_CACHE_DIR/prebuilt/$FULL" ] || fail "cache prune kept an unused package"
"$PIONC" fetch --json "$W/app" > /dev/null 2>&1 || fail "fetch"
[ -d "$PION_CACHE_DIR/prebuilt/$FULL" ] || fail "fetch did not fill the cache"
rm -f "$W/curl.log"
nocurl "$PIONC" build --offline "$W/app" -o "$W/out/off/app" || fail "build --offline after fetch"
nocurl "$PIONC" build "$W/app" -o "$W/out/off/app" || fail "build after fetch"
[ $WIN = 1 ] || [ ! -e "$W/curl.log" ] || fail "curl ran for a cached package"
"$PIONC" cache clear > /dev/null || fail "cache clear"
[ ! -d "$PION_CACHE_DIR/prebuilt/$FULL" ] || fail "cache clear kept a package"

if [ $WIN = 0 ]; then # the MSYS2 of CI has no git
  echo "[6/6] authorization"
  printf 'pub fn value() -> Int64 { 1L }\npub fn wait() -> Unit { () }\n' > "$W/zl/src/lib.pion"
  wf > "$W/zl/pion.toml" <<EOF
[package]
name = "zl"
version = "0.1.0"
$(section full "$HOST" full.txz "$FULL")
EOF
  git_fixture_init "$W/zl"
  git -C "$W/zl" add -A
  git -C "$W/zl" -c user.name=t -c user.email=t@example.com commit -qm init
  wf > "$W/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
zl = { git = "$URL/w/zl" }
EOF
  bad "authorization" 'error[E_EXTERNAL_NATIVE_DENIED]' "[prebuilt.full.$HOST] (prebuilt binary $URL/full.txz)" "[native] allow_deps"
fi
)

prebuilt_err_early() (
  setup_half err_early
  section_into _s_stat stat "$HOST" stat.tgz "$STAT" zv-1.2/libzv.a
  lib_toml "$LIBS
$_s_stat"
  choose stat
echo "[4/6] errors"
if [ "$HOST" = amd64_win ]; then OTHER=android_arm64; else OTHER=amd64_win; fi
bad_check() { # as `bad`, for `check`, which reads the manifests only
  _w=$1; shift
  if err="$(nocurl "$PIONC" check "$W/app" 2>&1)"; then fail "$_w: checked"; fi
  has "$err" "$_w" "$@"
}
choose nope
for f in bad bad_check; do
  $f "unknown name" 'E_PREBUILT_SELECT' "\`zl\` has no \`[prebuilt.nope" "(it has: stat.$HOST)"
done
app_toml '
[link.dep.zll]
prebuilt = "stat"'
for f in bad bad_check; do
  $f "unknown package" 'E_PREBUILT_SELECT' 'written for `zll`' '`app` uses no such package'
done
app_toml '
[dev-dependencies]
mid = { path = "../mid" }

[link.dep.zll]
prebuilt = "stat"'
printf '[package]\nname = "mid"\nversion = "0.1.0"\n' > "$W/mid/pion.toml"
printf 'pub fn v() -> Int64 { 1L }\n' > "$W/mid/src/lib.pion"
err="$("$PIONC" check "$W/app" 2>&1)" || fail "unknown package beside dev-dependencies: $err"
has "$err" "unknown package beside dev-dependencies" 'note: ' 'written for `zll`' '[dev-dependencies]'
if err="$("$PIONC" test "$W/app" 2>&1)"; then fail "test with an unknown package: passed"; fi
has "$err" "test with an unknown package" 'E_PREBUILT_SELECT' 'written for `zll`'
section_into _s_other full "$OTHER" full.txz "$FULL"
lib_toml "$LIBS
$_s_other"
choose full
bad "no package for the target" 'error[E_PREBUILT_SELECT]' "[prebuilt.full.$HOST]\` (it has: full.$OTHER)" "
[link.dep.zl.$HOST]
prebuilt = \"none\""
# Apple's three systems are three targets.
Z="$(printf '%064d' 0)"
if [ "$HOST" = arm64_apple ]; then
  lib_toml "$LIBS
$(section full ios_arm64 full.txz "$FULL")
$(section full ios_sim_arm64 full.txz "$FULL")"
  bad "iOS packages for a macOS program" 'error[E_PREBUILT_SELECT]' "(it has: full.ios_arm64, full.ios_sim_arm64)"
  for t in ios_arm64 ios_sim_arm64; do
    if err="$("$PIONC" build --target $t "$W/app" -o "$W/out/bad/app" 2>&1)"; then fail "dynamic library for $t: built"; fi
    has "$err" "dynamic library for $t" 'error[E_PREBUILT_SELECT]' "libzv" "does not embed or sign frameworks"
  done
  for o in lib/libzv.dylib Z.framework/Z; do
    lib_toml "$LIBS
$(section full ios_arm64 full.txz "$FULL" "$o")"
    if err="$("$PIONC" build --target ios_arm64 "$W/app" -o "$W/out/bad/app" 2>&1)"; then fail "objects $o for iOS: built"; fi
    has "$err" "objects $o for iOS" 'error[E_PREBUILT_SELECT]' "\`${o##*/}\`" "does not embed or sign frameworks"
  done
fi
lib_toml "$LIBS
$(section full "$HOST" full.txz "$Z")"
bad "wrong checksum" 'error[E_PREBUILT_FETCH]' "$Z" "$FULL" "nothing was kept"
[ ! -e "$PION_CACHE_DIR/prebuilt/$Z" ] || fail "a package with a wrong checksum was kept"
lib_toml "$LIBS
$(section full "$HOST" missing.tgz "$Z")"
bad "dead address" 'error[E_PREBUILT_FETCH]' "missing.tgz" "curl exit code"
lib_toml "$LIBS

[prebuilt.full.$HOST]
url = \"https://example.invalid/zv.tgz\"
sha256 = \"$Z\""
if err="$("$PIONC" build --offline "$W/app" -o "$W/out/bad/app" 2>&1)"; then fail "--offline: built"; fi
has "$err" "--offline" 'error[E_PREBUILT_FETCH]' "--offline" "pionc fetch"
if [ $WIN = 0 ]; then
  if err="$(PATH="$W/none" "$PIONC" build "$W/app" -o "$W/out/bad/app" 2>&1)"; then fail "no curl: built"; fi
  has "$err" "no curl" "\`curl\`, which is not on PATH"
fi
section_into _s_miss_obj stat "$HOST" stat.tgz "$STAT" zv-1.2/libother.a
lib_toml "$LIBS
$_s_miss_obj"
choose stat
bad "missing object" "\`zv-1.2/libother.a\`" "it has: " "zv-1.2/libzv.a"
if [ $WIN = 0 ]; then
  mkdir -p "$W/esc/lib"
  ln -s ../../../outside "$W/esc/lib/libzv.so"
  tar -czf "$TMP_DIR/esc.tgz" -C "$W/esc" lib
  E="$(sha "$TMP_DIR/esc.tgz")"
  lib_toml "$LIBS
$(section full "$HOST" esc.tgz "$E")"
  choose full
  bad "escaping link" "a link that leaves it: lib/libzv.so"
  [ ! -e "$PION_CACHE_DIR/prebuilt/$E" ] || fail "an escaping archive was kept"
  # Each step stays inside by its text, not on the disk.
  rm "$W/esc/lib/libzv.so"
  ln -s . "$W/esc/lib/here"
  ln -s here/here/../.. "$W/esc/lib/libzv.so"
  tar -czf "$TMP_DIR/esc.tgz" -C "$W/esc" lib
  lib_toml "$LIBS
$(section full "$HOST" esc.tgz "$(sha "$TMP_DIR/esc.tgz")")"
  bad "link through a link" "a link that leaves it: lib/libzv.so"
  # A name in letters of any language, whatever the locale; no backslash.
  mkdir -p "$W/name/lib" "$W/name/licenses"
  cp -R "$P/lib/." "$W/name/lib/"
  echo x > "$W/name/licenses/Lizenz-ü-許可.txt"
  tar -czf "$TMP_DIR/name.tgz" -C "$W/name" lib licenses
  lib_toml "$LIBS
cc_flags = [\"-I../pk/include\"]
$(section full "$HOST" name.tgz "$(sha "$TMP_DIR/name.tgz")")"
  LC_ALL=C "$PIONC" build "$W/app" -o "$W/out/name/app" 2> "$W/log" || { cat "$W/log" >&2; fail "a name that is not ASCII"; }
  [ -f "$W/out/name/licenses/zl/Lizenz-ü-許可.txt" ] || fail "a name that is not ASCII: $(ls "$W/out/name/licenses/zl")"
  echo "[SUMMARY] prebuilt: a name that is not ASCII unpacked with LC_ALL=C by $(tar --version | head -1)"
  echo x > "$W/name/licenses/a\\303"
  tar -czf "$TMP_DIR/back.tgz" -C "$W/name" lib licenses
  lib_toml "$LIBS
$(section full "$HOST" back.tgz "$(sha "$TMP_DIR/back.tgz")")"
  bad "a name with a backslash" "holds a path with a backslash"
  # The user's options for `tar` do not count: with `-P` it makes a link as it
  # is, and the next entry goes through it.
  mkdir -p "$W/esc/one" "$W/esc/two/lib" "$W/esc/outside"
  ln -s "$W/esc/outside" "$W/esc/one/lib"
  echo x > "$W/esc/two/lib/new"
  tar -cf "$TMP_DIR/esc.tar" -C "$W/esc/one" lib
  tar -rf "$TMP_DIR/esc.tar" -C "$W/esc/two" lib/new
  gzip -c "$TMP_DIR/esc.tar" > "$TMP_DIR/through.tgz"
  lib_toml "$LIBS
$(section full "$HOST" through.tgz "$(sha "$TMP_DIR/through.tgz")")"
  export TAR_OPTIONS=-P
  bad "TAR_OPTIONS=-P" 'error[E_PREBUILT_FETCH]'
  unset TAR_OPTIONS
  [ -z "$(ls "$W/esc/outside")" ] || fail "TAR_OPTIONS=-P: a file outside the package was written"
  echo x > "$W/esc/up"
  for f in ../up "$W/esc/up"; do
    (cd "$W/esc/lib" && tar -czPf "$TMP_DIR/esc2.tgz" "$f") 2> /dev/null
    E="$(sha "$TMP_DIR/esc2.tgz")"
    lib_toml "$LIBS
$(section full "$HOST" esc2.tgz "$E")"
    bad "path outside the archive" "holds a path outside itself: $f"
    [ ! -e "$PION_CACHE_DIR/prebuilt/$E" ] || fail "an archive with $f was kept"
  done
  # A library that says no name, or a path of the machine it was built on.
  for id in "" /opt/zv/lib/$SHIP; do
    rm -rf "$W/id"
    mkdir -p "$W/id/lib"
    if [ "$UNAME_S" = Darwin ]; then
      id="${id:-libzv.dylib}"
      $CC -shared -DVAL=7 -install_name "$id" -o "$W/id/lib/libzv.dylib" "$W/z.c"
      want="install name \`$id\`"; like="@rpath/libzv.dylib"
    else
      $CC -shared -fPIC -DVAL=7 ${id:+"-Wl,-soname,$id"} -o "$W/id/lib/libzv.so" "$W/z.c"
      want="SONAME \`$id\`"; like="libzv.so"
    fi
    tar -czf "$TMP_DIR/id.tgz" -C "$W/id" lib
    lib_toml "$LIBS
$(section full "$HOST" id.tgz "$(sha "$TMP_DIR/id.tgz")")"
    choose full
    bad "name inside the library" 'error[E_PREBUILT_FETCH]' "$want" "one like \`$like\`"
  done
  # `http://` is refused, as an address and after a redirect.
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/curl.args"\nexit 1\n' "$W" > "$W/fake/curl2"
  mkdir -p "$W/fake2"
  mv "$W/fake/curl2" "$W/fake2/curl"
  chmod +x "$W/fake2/curl"
  lib_toml "$LIBS

[prebuilt.full.$HOST]
url = \"https://example.invalid/zv.tgz\"
sha256 = \"$Z\""
  if PATH="$W/fake2:$PATH" "$PIONC" build "$W/app" -o "$W/out/bad/app" > /dev/null 2>&1; then fail "failing curl: built"; fi
  [ "$(grep -A1 '^--proto-redir$' "$W/curl.args" | tail -n 1)" = "=https" ] || fail "curl may follow a redirect to http"
  [ "$(grep -A1 '^--speed-time$' "$W/curl.args" | tail -n 1)" = 20 ] || fail "curl may wait for ever"
  [ "$(grep -A1 '^--connect-timeout$' "$W/curl.args" | tail -n 1)" = 10 ] || fail "curl may wait long for a connection"
fi
)

prebuilt_net() (
  setup_half err_net
  Z="$(printf '%064d' 0)"
  if [ $WIN = 0 ]; then
  # The network, played by a server: its answer goes by the first directory of
  # the address, and by how often that address was asked. A mirror reaches it.
  echo "  a download that breaks off, a mirror"
  wf > "$W/net.py" <<'EOF'
import http.server, sys
data = open(sys.argv[1], "rb").read()
log, ready = open(sys.argv[2], "a"), sys.argv[3]
asked = {}

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        kind = self.path.split("/")[1]
        n = asked[self.path] = asked.get(self.path, 0) + 1
        at = self.headers.get("Range")
        log.write("%s %d %s\n" % (self.path, n, at or "-"))
        log.flush()
        half = len(data) // 2
        if kind == "busy" and n < 3 or kind == "dead":
            return self.answer(503, b"", 0)
        if kind == "gone":
            return self.answer(404, b"", 0)
        body = data
        if kind == "other" and n == 1:
            body = bytes(len(data))
        begin = int(at[6:].rstrip("-")) if at and kind not in ("whole", "never") else 0
        if begin >= len(body):
            return self.answer(416, b"", 0)
        end = len(body)
        if kind == "never" or n == 1 and kind in ("cut", "whole", "other") or kind == "stop" and n <= 5:
            end = half if begin < half else begin
        self.answer(206 if begin else 200, body[begin:end], len(body) - begin, begin, len(body))

    def answer(self, code, body, length, begin=0, total=0):
        self.send_response(code)
        self.send_header("Content-Length", str(length))
        if code == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (begin, total - 1, total))
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(ready, "w") as f:
    f.write("%d\n" % s.server_port)
s.serve_forever()
EOF
  mkfifo "$W/port"
  python3 -S "$W/net.py" "$TMP_DIR/full.txz" "$W/net.log" "$W/port" &
  NET=$!
  trap 'kill "$NET" 2> /dev/null || true; wait "$NET" 2> /dev/null || true' EXIT
  read -r port < "$W/port"
  net() { # <kind>: the package at an address of that kind, which nothing else asks
    lib_toml "$LIBS

[prebuilt.full.$HOST]
url = \"https://$1/v1/zv.tgz\"
sha256 = \"${2:-$FULL}\""
    : > "$W/net.log"
    "$PIONC" cache clear > /dev/null
  }
  asked() { # <what> <line>...: just these questions
    _w=$1; shift
    printf '%s\n' "$@" > "$W/want.log"
    cmp -s "$W/want.log" "$W/net.log" || { diff "$W/want.log" "$W/net.log" >&2 || true; fail "$_w: what the server was asked"; }
  }
  comes() { # <what>
    "$PIONC" build "$W/app" -o "$W/out/net/app" > "$W/log" 2>&1 || { cat "$W/log" >&2; fail "$1: did not build"; }
    [ "$("$W/out/net/app")" = 1007 ] || fail "$1: value"
    [ ! -e "$PART" ] || fail "$1: left $PART"
  }
  choose full
  PART="$PION_CACHE_DIR/prebuilt/$FULL.part"
  HALF=$(($(wc -c < "$TMP_DIR/full.txz") / 2))
  export no_proxy=127.0.0.1 PION_PREBUILT_MIRROR="http://127.0.0.1:$port" PION_TEST_PREBUILT_RETRY_MS=0
  net cut
  comes "cut half way"
  asked "cut half way" "/cut/v1/zv.tgz 1 -" "/cut/v1/zv.tgz 2 bytes=$HALF-"
  has "$(cat "$W/log")" "cut half way" "from http://127.0.0.1:$port/cut/v1/zv.tgz" "broke off"
  net busy
  comes "a server that is busy"
  asked "a server that is busy" "/busy/v1/zv.tgz 1 -" "/busy/v1/zv.tgz 2 -" "/busy/v1/zv.tgz 3 -"
  # A server that cannot go on, and one that had another file the first time.
  for k in whole other; do
    net $k
    comes "$k"
    asked "$k" "/$k/v1/zv.tgz 1 -" "/$k/v1/zv.tgz 2 bytes=$HALF-" "/$k/v1/zv.tgz 3 -"
  done
  # Given up: what came stays, and the next build goes on there.
  net stop
  bad "a network that stays away" 'error[E_PREBUILT_FETCH]' "/stop/v1/zv.tgz" "curl exit code" "the next build goes on after"
  [ "$(wc -c < "$PART" | tr -d ' ')" = $HALF ] || fail "a network that stays away: nothing was kept"
  comes "the build after that"
  [ "$(tail -n 1 "$W/net.log")" = "/stop/v1/zv.tgz 6 bytes=$HALF-" ] || fail "the build after that: $(cat "$W/net.log")"
  # Cut short each time by a server that never goes on: an end all the same.
  net never
  bad "cut short for ever" 'error[E_PREBUILT_FETCH]' "/never/v1/zv.tgz" "curl exit code"
  [ "$(wc -l < "$W/net.log" | tr -d ' ')" = 7 ] || fail "cut short for ever: $(cat "$W/net.log")"
  # What the last build left is whole already, or longer than the file.
  net cut
  mkdir -p "${PART%/*}"
  cp "$TMP_DIR/full.txz" "$PART"
  comes "a whole one left"
  [ ! -s "$W/net.log" ] || fail "a whole one left: downloaded again"
  net plain
  { cat "$TMP_DIR/full.txz"; echo more; } > "$PART"
  comes "a longer one left"
  # Nothing to wait for: said at once, nothing kept.
  net gone
  bad "no such file" 'error[E_PREBUILT_FETCH]' "404"
  asked "no such file" "/gone/v1/zv.tgz 1 -"
  net plain "$Z"
  bad "a mirror with something else" 'error[E_PREBUILT_FETCH]' "wrong checksum" "from http://127.0.0.1:$port/plain" "nothing was kept"
  [ ! -e "$PION_CACHE_DIR/prebuilt/$Z.part" ] || fail "a mirror with something else: kept"
  # What was left is removed with the rest.
  net plain
  echo x > "$PART"
  "$PIONC" cache clear > /dev/null
  [ ! -e "$PART" ] || fail "cache clear left $PART"
  # A directory; what stands before the address's own `https://` as well.
  mkdir -p "$W/mirror/plain/v1"
  cp "$TMP_DIR/full.txz" "$W/mirror/plain/v1/zv.tgz"
  PION_PREBUILT_MIRROR="file://$W/mirror/"
  comes "a directory as the mirror"
  net plain
  "$PIONC" build --offline "$W/app" -o "$W/out/net/app" > "$W/log" 2>&1 || { cat "$W/log" >&2; fail "a directory as the mirror, --offline"; }
  # It names no share, and no package leads out of it.
  for k in plain/v1/../../plain plain/%2E%2e 'plain?/../plain'; do
    net "$k"
    bad "an address that leaves the directory" 'error[E_PREBUILT_FETCH]' "not a plain path" "$k"
  done
  net plain
  for k in "file://server/share" "file:////server/share" 'file:///\\server'; do
    PION_PREBUILT_MIRROR="$k"
    bad "a network share as the mirror" 'error[E_PREBUILT_FETCH]' "names a folder of this machine"
  done
  net plain
  PION_PREBUILT_MIRROR="http://127.0.0.1:$port/proxy/https://"
  comes "a mirror that takes the whole address"
  asked "a mirror that takes the whole address" "/proxy/https://plain/v1/zv.tgz 1 -"
  net plain
  PION_PREBUILT_MIRROR="mirror.example"
  bad "a mirror without https://" 'error[E_PREBUILT_FETCH]' "PION_PREBUILT_MIRROR has to begin with https://"
  unset PION_PREBUILT_MIRROR no_proxy PION_TEST_PREBUILT_RETRY_MS
  kill "$NET" 2> /dev/null || true
  wait "$NET" 2> /dev/null || true
  trap - EXIT
fi
)

prebuilt_err_archive() (
  setup_half err_arc
  Z="$(printf '%064d' 0)"
# --- what an archive may not do, for a program that uses the library itself
# (`app`) or gets it through another package (`far`) ---
wf > "$W/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
zl = { path = "../zl" }
EOF
printf 'import "zl"\npub fn v() -> Int64 { zl::value() }\n' > "$W/mid/src/lib.pion"
mkdir -p "$W/far/src"
printf 'import "mid"\nfn main(world : World) -> Unit { io_println(world, mid::v().to_string()) }\n' > "$W/far/src/main.pion"
wf > "$W/far/pion.toml" <<'EOF'
[package]
name = "far"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }

[link.dep.zl]
prebuilt = "full"
EOF
choose full
BY="app far"
refused() { # <what> <needle>...: the build beside the program's own pion.toml fails, which stays
  _r=$1; shift
  for p in $BY; do
    cp "$W/$p/pion.toml" "$W/toml.keep"
    if err="$("$PIONC" build "$W/$p" -o "$W/$p/prog" 2>&1)"; then fail "$_r ($p): built"; fi
    cmp -s "$W/toml.keep" "$W/$p/pion.toml" || fail "$_r ($p): pion.toml was overwritten"
    has "$err" "$_r ($p)" "$@"
  done
}
use() { # <archive> [objects]
  case "$1" in
    full.txz) _u_sha="$FULL" ;;
    stat.tgz) _u_sha="$STAT" ;;
    flat.tgz) _u_sha="$FLAT" ;;
    half.txz) _u_sha="$HALF_SHA" ;;
    sum.txz)  _u_sha="$SUM_SHA" ;;
    *) sha_into _u_sha "$TMP_DIR/$1" ;;
  esac
  section_into _u_sec full "$HOST" "$1" "$_u_sha" ${2:+"$2"}
  lib_toml "$LIBS
$_u_sec"
}
use full.txz
for p in $BY; do
  # A file of that name that pionc did not place stays.
  echo mine > "$W/$p/$SHIP"
done
refused "a library of the user" 'error[E_PREBUILT_FETCH]' "$SHIP" "did not put there"
for p in $BY; do
  first_line_eq "$W/$p/$SHIP" mine || fail "the user's own library was replaced ($p)"
  rm "$W/$p/$SHIP"
done
# Broken before its SHA-256 was taken: nothing of it is used, or kept.
BY=app
for a in half sum; do
  use $a.txz
  refused "$a.txz" 'error[E_PREBUILT_FETCH]' "$URL/$a.txz" "is cut off or damaged inside, though its SHA-256 is right"
  if [ "$a" = half ]; then _k_sha="$HALF_SHA"; else _k_sha="$SUM_SHA"; fi
  kept="$PION_CACHE_DIR/prebuilt/$_k_sha"
  [ ! -e "$kept" ] && [ ! -e "$kept.part" ] || fail "$a.txz: something was kept"
done
if [ $WIN = 0 ]; then
  # One that `pionc` leaves to `tar`.
  if [ "$UNAME_S" = Darwin ] || command -v xz > /dev/null; then
    use x86.txz
    "$PIONC" build "$W/app" -o "$W/out/x86/app" 2> "$W/log" || { cat "$W/log" >&2; fail "a .tar.xz with another filter"; }
    [ "$("$W/out/x86/app")" = 1007 ] || fail "a .tar.xz with another filter: value"
  fi
  BY=far
  for p in $BY; do ln -s ../victim "$W/$p/$SHIP"; done
  refused "a link of the user" 'error[E_PREBUILT_FETCH]' "did not put there"
  for p in $BY; do rm "$W/$p/$SHIP"; mkdir "$W/$p.else"; ln -s "../$p.else" "$W/$p/licenses"; done
  refused "a linked directory" 'error[E_PREBUILT_FETCH]' "licenses is not a directory"
  for p in $BY; do
    [ -z "$(ls "$W/$p.else")" ] && [ ! -e "$W/victim" ] || fail "a link was followed"
    [ ! -e "$W/$p/$SHIP" ] || fail "a build that fails placed the library"
    rm "$W/$p/licenses"
  done
  if err="$("$PIONC" build "$W/app" --emit-cdylib "$W/out/cd/$SHIP" 2>&1)"; then fail "output and library of one name: built"; fi
  has "$err" "output and library of one name" 'error[E_PREBUILT_SELECT]' "another name"
  # The name inside becomes the name of a file.
  rm -rf "$W/id"
  mkdir -p "$W/id/lib"
  if [ "$UNAME_S" = Darwin ]; then
    $CC -shared -DVAL=7 -install_name @rpath/zv.so.toml -o "$W/id/lib/libzv.dylib" "$W/z.c"
  else
    $CC -shared -fPIC -DVAL=7 -Wl,-soname,zv.so.toml -o "$W/id/lib/libzv.so" "$W/z.c"
  fi
  tar -czf "$TMP_DIR/id.tgz" -C "$W/id" lib
  BY=app
  use id.tgz
  refused "a library named zv.so.toml" 'error[E_PREBUILT_FETCH]' "zv.so.toml\`, which is no name of a dynamic library"
  # A directory its owner cannot list hides nothing; one they cannot write to
  # is still removed. tar would not read the first, so python writes it.
  cp "$S/libzv.a" "$TMP_DIR/outside.a"
  python3 -S - "$TMP_DIR" "$P/licenses/Z.txt" <<'PY'
import io, sys, tarfile
d, text = sys.argv[1:]
def directory(t, name, mode):
    i = tarfile.TarInfo(name)
    i.type, i.mode = tarfile.DIRTYPE, mode
    t.addfile(i)
def link(t, name, to):
    i = tarfile.TarInfo(name)
    i.type, i.linkname = tarfile.SYMTYPE, to
    t.addfile(i)
with tarfile.open(d + "/shut.tgz", "w:gz") as t:
    directory(t, "lib", 0o311)
    link(t, "lib/libzv.a", d + "/outside.a")
with tarfile.open(d + "/fixed.tgz", "w:gz") as t:
    directory(t, "lib", 0o555)
    t.add(d + "/outside.a", "lib/libzv.a")
    directory(t, "licenses", 0o555)
    t.add(text, "licenses/Foo::Bar.3")
for name, mode in ("/big.tgz", "w:gz"), ("/big.txz", "w:xz"):
    with tarfile.open(d + name, mode) as t:
        i = tarfile.TarInfo("lib/libzv.a")
        i.size = 5 << 20
        t.addfile(i, io.BytesIO(bytes(i.size)))
# Says it unpacks to one byte.
with tarfile.open(d + "/sparse.tgz", "w:gz", format=tarfile.PAX_FORMAT, compresslevel=1) as t:
    i = tarfile.TarInfo("lib/libzv.a")
    i.size = 5 << 20
    i.pax_headers = {"GNU.sparse.size": "1", "GNU.sparse.numblocks": "1", "GNU.sparse.map": "0,%d" % i.size}
    t.addfile(i, io.BytesIO(bytes(i.size)))
with tarfile.open(d + "/loose.tgz", "w:gz") as t:
    t.add(d + "/outside.a", "lib/libzv.a")
    link(t, "licenses/gone", "nothing")
PY
  use shut.tgz lib/libzv.a
  refused "a link in a directory that cannot be listed" 'error[E_PREBUILT_FETCH]' "a link that leaves it: lib/libzv.a"
  BY=far
  use loose.tgz lib/libzv.a
  refused "a licence that is a broken link" 'error[E_PREBUILT_FETCH]' "\`licenses/gone\` is a link to a directory or to nothing"
  # Neither a download nor an archive without end is taken whole.
  export PION_PREBUILT_MAX_MB=1
  for BY in app far; do
    use big.tgz
    # bsdtar unpacks no more than what the archive says.
    [ $BY = app ] || [ "$UNAME_S" = Darwin ] || use sparse.tgz
    refused "a large archive" 'error[E_PREBUILT_FETCH]' "unpacks to more than 4 MB" PION_PREBUILT_MAX_MB
  done
  BY=app
  use big.txz
  refused "a large .tar.xz" 'error[E_PREBUILT_FETCH]' "unpacks to more than 4 MB" PION_PREBUILT_MAX_MB
  # `curl` knows no size for a device, as for a server that tells none.
  lib_toml "$LIBS

[prebuilt.full.$HOST]
url = \"file:///dev/zero\"
sha256 = \"$Z\""
  refused "a download without end" 'error[E_PREBUILT_FETCH]' "is larger than 1 MB"
  # An old `curl`, which then has no limit.
  mkdir -p "$W/fake3"
  printf '#!/bin/sh\nwhile [ "$1" != -o ]; do shift; done\nexec dd if=/dev/zero of="$2" bs=65536 count=1024\n' > "$W/fake3/curl"
  chmod +x "$W/fake3/curl"
  if err="$(PATH="$W/fake3:$PATH" "$PIONC" build "$W/app" -o "$W/out/bad/app" 2>&1)"; then fail "old curl: built"; fi
  has "$err" "old curl" "is larger than 1 MB"
  unset PION_PREBUILT_MAX_MB
  if [ "$UNAME_S" = Darwin ]; then
    # Of a universal library the name for the target counts, not the first.
    if [ "$HOST" = arm64_apple ]; then A=arm64 B=x86_64; else A=x86_64 B=arm64; fi
    rm -rf "$W/id"
    mkdir -p "$W/id/lib"
    $CC -arch $A -shared -DVAL=7 -install_name "@rpath/$SHIP" -o "$W/a.dylib" "$W/z.c"
    $CC -arch $B -shared -DVAL=7 -install_name "/opt/zv/$SHIP" -o "$W/b.dylib" "$W/z.c"
    lipo -create "$W/a.dylib" "$W/b.dylib" -output "$W/id/lib/libzv.dylib"
    cp -R "$P/include" "$W/id/"
    tar -czf "$TMP_DIR/uni.tgz" -C "$W/id" include lib
    use uni.tgz
    "$PIONC" build "$W/app" -o "$W/out/uni/app" 2> "$W/log" || { cat "$W/log" >&2; fail "a universal library"; }
    [ "$("$W/out/uni/app")" = 1007 ] || fail "a universal library: value"
  fi
fi
section_into _s_full full "$HOST" full.txz "$FULL"
lib_toml "$LIBS
$_s_full"
wf > "$W/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
zl = { path = "../zl" }

[link.dep.zl]
prebuilt = "full"
EOF
printf 'import "zl"\npub fn v() -> Int64 { zl::value() }\n' > "$W/mid/src/lib.pion"
section_into _s_full full "$HOST" full.txz "$FULL"
section_into _s_stat stat "$HOST" stat.tgz "$STAT" zv-1.2/libzv.a
lib_toml "$LIBS
$_s_full
$_s_stat"
app_toml 'mid = { path = "../mid" }
[link.dep.zl]
prebuilt = "stat"'
[ "$("$PIONC" run "$W/app" 2> /dev/null)" = 1009 ] || fail "a library decided for the program"
"$PIONC" test "$W/mid" > "$W/log" 2>&1 || { cat "$W/log" >&2; fail "the package under test may choose"; }
if [ $WIN = 0 ]; then
  # Last here, for it empties the cache.
  use fixed.tgz lib/libzv.a
  choose full
  "$PIONC" build "$W/app" -o "$W/out/fixed/app" 2> "$W/log" || { cat "$W/log" >&2; fail "read-only directories"; }
  [ -f "$W/out/fixed/licenses/zl/Foo::Bar.3" ] || fail "a licence with a colon in its name"
  "$PIONC" cache clear > /dev/null || fail "cache clear with read-only directories"
  [ ! -d "$PION_CACHE_DIR/prebuilt/$(sha "$TMP_DIR/fixed.tgz")" ] || fail "read-only directories stay in the cache"
  section_into _s_full full "$HOST" full.txz "$FULL"
  lib_toml "$LIBS
$_s_full"
fi

)

run_lanes() {
  _rg_suite="$1"
  shift
  if [ -n "${PION_E2E_GROUP_JOBS:-}" ]; then
    _rg_max="$PION_E2E_GROUP_JOBS"
  elif [ "$(uname -s)" = Darwin ]; then
    _rg_cpus="$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1)"
    _rg_max=3
    [ "$_rg_cpus" -lt "$_rg_max" ] && _rg_max="$_rg_cpus"
  else
    _rg_cpus="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
    _rg_max=2
    [ "$_rg_cpus" -lt "$_rg_max" ] && _rg_max="$_rg_cpus"
  fi
  [ "$_rg_max" -ge 1 ] || _rg_max=1
  if [ "$_rg_max" -eq 1 ]; then
    _rg_cas="$TMP_DIR/serial_cas"
    mkdir -p "$_rg_cas"
    for _lane in "$@"; do
      for _rg_fn in $_lane; do
        _rg_dir="$TMP_DIR/grp_${_rg_fn}"
        (
          TMP_DIR="$_rg_dir"
          export PION_CACHE_DIR="$_rg_cas"
          "$_rg_fn"
        )
      done
    done
    return 0
  fi
  _rg_pids=""
  _rg_names=""
  _rg_rc=0
  _rg_cleanup() {
    for _p in $_rg_pids; do
      kill "$_p" 2>/dev/null || true
    done
    for _p in $_rg_pids; do
      wait "$_p" 2>/dev/null || true
    done
  }
  trap '_rg_cleanup; rm -rf "$TMP_DIR"' EXIT
  trap '_rg_cleanup; exit 1' HUP INT TERM
  _rg_idx=0
  for _lane in "$@"; do
    _rg_idx=$((_rg_idx + 1))
    _rg_lfile="$TMP_DIR/lane_${_rg_idx}.log"
    _rg_rfile="$TMP_DIR/lane_${_rg_idx}.rc"
    _rg_cas="$TMP_DIR/lane_${_rg_idx}_cas"
    mkdir -p "$_rg_cas"
    (
      set -eu
      _grc=0
      (
        for _rg_fn in $_lane; do
          _rg_dir="$TMP_DIR/grp_${_rg_fn}"
          (
            TMP_DIR="$_rg_dir"
            export PION_CACHE_DIR="$_rg_cas"
            "$_rg_fn"
          )
        done
      ) >"$_rg_lfile" 2>&1 || _grc=$?
      echo "$_grc" >"$_rg_rfile"
      exit "$_grc"
    ) &
    _rg_pids="${_rg_pids:+$_rg_pids }$!"
    _rg_names="${_rg_names:+$_rg_names }$_rg_idx"
  done
  for _r_name in $_rg_names; do
    set -- $_rg_pids
    _r_pid="$1"
    shift
    _rg_pids="$*"
    _r_st=0
    wait "$_r_pid" || _r_st=$?
    if [ -f "$TMP_DIR/lane_${_r_name}.log" ]; then
      cat "$TMP_DIR/lane_${_r_name}.log"
    fi
    _r_code="$(cat "$TMP_DIR/lane_${_r_name}.rc" 2>/dev/null || echo missing)"
    if [ "$_r_st" -ne 0 ] || [ "$_r_code" != "0" ]; then
      echo "FAIL: $_rg_suite lane $_r_name (wait=$_r_st, status=$_r_code)" >&2
      _rg_rc=1
    fi
  done
  trap 'rm -rf "$TMP_DIR"' EXIT
  trap - HUP INT TERM
  return "$_rg_rc"
}

if [ "$(uname -s)" = Darwin ] && [ "${PION_E2E_GROUP_JOBS:-3}" -ge 3 ] && [ "$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1)" -ge 3 ]; then
  run_lanes prebuilt \
    "prebuilt_core_1 prebuilt_core_2" \
    "prebuilt_core_356 prebuilt_err_early prebuilt_err_archive" \
    "prebuilt_net"
else
  run_lanes prebuilt \
    "prebuilt_core_1 prebuilt_core_2 prebuilt_core_356" \
    "prebuilt_err_early prebuilt_err_archive prebuilt_net"
fi

echo "PASS: prebuilt native libraries"
