#!/bin/sh
# E2E: plain Linux links run `ld.lld` directly with the argv `cc -fuse-ld=lld`
# would run (read once from `cc -###`, cached in `$PION_CACHE_DIR/ccver/
# lldcmd_*.txt`), skipping the driver, collect2 and the LTO plugin. The linked
# executable must equal the driver-linked one byte for byte; user libraries /
# flags and `PION_NO_DIRECT_LD=1` link through the driver; a damaged cached
# command is revalidated and re-probed.
set -eu

if [ "$(uname -s)" != "Linux" ]; then
  echo "[PASS] linux_direct_lld skipped on non-Linux host ($(uname -s))"
  exit 0
fi

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(cd "$(dirname "$PIONC")" && pwd)/$(basename "$PIONC")" ;;
esac
ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_linux_direct_lld.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_QBE="${PION_QBE:-$ROOT_DIR/out/qbe}"
export PION_RT_LIB="${PION_RT_LIB:-$ROOT_DIR/out/libpionrt.a}"
unset PION_NO_DIRECT_LD PION_NO_FAST_LD COMPILER_PATH || true

fail() {
  echo "FAIL: linux_direct_lld $*" >&2
  exit 1
}

if ! command -v ld.lld > /dev/null 2>&1; then
  echo "[PASS] linux_direct_lld skipped (no ld.lld on PATH)"
  exit 0
fi

PKG="$TMP_DIR/pkg"
mkdir -p "$PKG/src"
printf '[package]\nname = "direct_lld_pkg"\nversion = "0.1.0"\n' > "$PKG/pion.toml"
cat > "$PKG/src/main.pion" <<'PION'
pub fn main(world : World) -> Unit {
  let xs = [3, 1, 2]
  io_println(world, "direct " + (xs[0] * 100 + xs[1] * 10 + xs[2]).to_string())
}
PION

# link <name> <cas> [env...] [-- extra pionc args]: build into $TMP_DIR/<name>/app
link() {
  name="$1"
  cas="$2"
  shift 2
  mkdir -p "$TMP_DIR/$name"
  env PION_CACHE_DIR="$cas" PION_CAS_TRACE=1 "$@" "$PIONC" build --release -o "$TMP_DIR/$name/app" "$PKG" \
    2> "$TMP_DIR/$name.err" || { cat "$TMP_DIR/$name.err" >&2; fail "$name: build failed"; }
  [ "$("$TMP_DIR/$name/app")" = "direct 312" ] || fail "$name: wrong output"
}

echo "=== linux_direct_lld [1/5]: direct ld.lld == driver link, byte for byte ==="
link direct "$TMP_DIR/cas_direct"
if ! grep -q '^\[link\] direct /.*ld\.lld' "$TMP_DIR/direct.err"; then
  # Host driver without `-fuse-ld=lld` support (or a driver this does not model): nothing to compare.
  grep -q '^\[link\] direct' "$TMP_DIR/direct.err" && fail "unexpected direct linker"
  echo "[PASS] linux_direct_lld skipped (host link does not use ld.lld)"
  exit 0
fi
link driver "$TMP_DIR/cas_driver" PION_NO_DIRECT_LD=1
grep -q '^\[link\] direct' "$TMP_DIR/driver.err" && fail "PION_NO_DIRECT_LD=1 linked directly"
cmp -s "$TMP_DIR/direct/app" "$TMP_DIR/driver/app" || fail "direct and driver links differ"
ls "$TMP_DIR"/cas_direct/ccver/lldcmd_*.txt > /dev/null 2>&1 || fail "no cached ld.lld command"
echo "  direct == driver (OK)"

echo "=== linux_direct_lld [2/5]: user libraries go through the driver ==="
mkdir -p "$TMP_DIR/userlib"
PION_CACHE_DIR="$TMP_DIR/cas_direct" PION_CAS_TRACE=1 "$PIONC" build --release -l m -o "$TMP_DIR/userlib/app" "$PKG" \
  2> "$TMP_DIR/userlib.err" || { cat "$TMP_DIR/userlib.err" >&2; fail "userlib build failed"; }
grep -q '^\[link\] direct' "$TMP_DIR/userlib.err" && fail "-l m linked directly"
[ "$("$TMP_DIR/userlib/app")" = "direct 312" ] || fail "userlib: wrong output"
echo "  -l m -> driver (OK)"

echo "=== linux_direct_lld [3/5]: a damaged cached command is re-probed ==="
for f in "$TMP_DIR"/cas_direct/ccver/lldcmd_*.txt; do printf -- '--bogus-option\n' >> "$f"; done
# A code change (new objects), so the link runs instead of hitting the bin cache.
sed 's/\[3, 1, 2\]/[3, 1, 2, 9]/' "$PKG/src/main.pion" > "$PKG/src/main.new" && mv "$PKG/src/main.new" "$PKG/src/main.pion"
grep -q '2, 9\]' "$PKG/src/main.pion" || fail "edit did not apply"
link reprobe "$TMP_DIR/cas_direct"
grep -q '^\[link\] direct /.*ld\.lld' "$TMP_DIR/reprobe.err" || fail "re-probe did not link directly"
grep -q -- '--bogus-option' "$TMP_DIR"/cas_direct/ccver/lldcmd_*.txt && fail "damaged command kept"
link reprobe_drv "$TMP_DIR/cas_driver2" PION_NO_DIRECT_LD=1
cmp -s "$TMP_DIR/reprobe/app" "$TMP_DIR/reprobe_drv/app" || fail "re-probed direct link differs from the driver"
echo "  damaged entry re-probed, still == driver (OK)"

echo "=== linux_direct_lld [4/5]: a driver that drops -fuse-ld=lld is not bypassed ==="
REAL_CC="$(command -v "${CC:-cc}")"
cat > "$TMP_DIR/dropcc.sh" <<SH
#!/bin/sh
args=""
for a in "\$@"; do
  case "\$a" in
    -fuse-ld=lld) ;;
    *) args="\$args \"\$a\"" ;;
  esac
done
eval exec "$REAL_CC" "\$args"
SH
chmod +x "$TMP_DIR/dropcc.sh"
link dropcc "$TMP_DIR/cas_dropcc" CC="$TMP_DIR/dropcc.sh"
grep -q '^\[link\] direct' "$TMP_DIR/dropcc.err" && fail "driver without -fuse-ld=lld bypassed"
echo "  wrapper driver -> driver link (OK)"

echo "=== linux_direct_lld [5/5]: the probe writes nowhere but the cache; TOOLCHAINS bypasses it ==="
# A script driver is never probed: it may ignore `-###` and act on the probe as
# a link (write its `-o` target, wait on a test barrier), so nothing may reach
# it with `-###`, and nothing may land in the build's working directory.
cat > "$TMP_DIR/stubcc.sh" <<SH
#!/bin/sh
out=""; prev=""
for a in "\$@"; do [ "\$prev" = "-o" ] && out="\$a"; [ "\$a" = "-###" ] && echo probed >> "$TMP_DIR/stubcc.probed"; prev="\$a"; done
[ -n "\$out" ] && printf partial > "\$out"
exec "$REAL_CC" "\$@"
SH
chmod +x "$TMP_DIR/stubcc.sh"
mkdir -p "$TMP_DIR/cwd"
(cd "$TMP_DIR/cwd" && link stubcc "$TMP_DIR/cas_stubcc" CC="$TMP_DIR/stubcc.sh")
[ -z "$(ls -A "$TMP_DIR/cwd")" ] || fail "probe wrote into the working directory: $(ls -A "$TMP_DIR/cwd")"
[ ! -e "$TMP_DIR/stubcc.probed" ] || fail "script driver was probed with -###"
grep -q '^\[link\] direct' "$TMP_DIR/stubcc.err" && fail "script driver bypassed"
[ -z "$(find "$TMP_DIR/cas_stubcc/ccver" -name '.lldprobe.*' 2>/dev/null)" ] || fail "probe directory left behind"
link toolchains "$TMP_DIR/cas_tc" TOOLCHAINS=foo
grep -q '^\[link\] direct' "$TMP_DIR/toolchains.err" && fail "TOOLCHAINS set but linked directly"
ls "$TMP_DIR"/cas_tc/ccver/lldcmd_*.txt > /dev/null 2>&1 && fail "TOOLCHAINS set but ld.lld command cached"
echo "  script driver never probed, no stray output, TOOLCHAINS -> driver (OK)"
echo "[PASS] linux_direct_lld"
