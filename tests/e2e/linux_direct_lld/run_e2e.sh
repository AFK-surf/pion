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
unset PION_NO_DIRECT_LD PION_NO_FAST_LD COMPILER_PATH LIBRARY_PATH GCC_EXEC_PREFIX COLLECT_GCC_OPTIONS CCC_OVERRIDE_OPTIONS CLANG_CONFIG_FILE_USER_DIR CLANG_CONFIG_FILE_SYSTEM_DIR || true

fail() {
  echo "FAIL: linux_direct_lld $*" >&2
  exit 1
}

if ! command -v ld.lld > /dev/null 2>&1; then
  # Check standard distro LLVM bin dirs before falling back to a shim.
  for _llvm_lld in /usr/lib/llvm-*/bin/ld.lld; do
    if [ -x "$_llvm_lld" ]; then
      PATH="$(dirname "$_llvm_lld"):$PATH"
      export PATH
      break
    fi
  done
fi
if ! command -v ld.lld > /dev/null 2>&1; then
  # Minimal Linux runners (e.g. GitHub Actions ubuntu without lld) still have
  # GCC + GNU ld: provide an ld-delegating ld.lld wrapper (same pattern as
  # linux_fast_ld) so direct-lld probing, allowlisting, caching, execution, and
  # fail-open fallback are always exercised in CI rather than silently skipped.
  REAL_LD="$(command -v ld || true)"
  if [ -z "$REAL_LD" ]; then
    [ "${CI:-}" = "true" ] && fail "no ld.lld or ld available in CI"
    echo "[PASS] linux_direct_lld skipped (no ld.lld or ld on PATH)"
    exit 0
  fi
  BIN_SHIM="$TMP_DIR/bin_lld_shim"
  mkdir -p "$BIN_SHIM"
  cat > "$BIN_SHIM/ld.mold" <<'EOF'
#!/bin/sh
echo "not-a-mold-binary 0.0"
exit 0
EOF
  cat > "$BIN_SHIM/ld.lld" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  echo "LLD 19.1.7 (pion direct_lld e2e wrapper)"
  exit 0
fi
exec "$REAL_LD" "\$@"
EOF
  chmod +x "$BIN_SHIM/ld.mold" "$BIN_SHIM/ld.lld"
  PATH="$BIN_SHIM:$PATH"
  export PATH
elif command -v ld.mold > /dev/null 2>&1; then
  # Mask ld.mold with a non-mold stub so auto-selection picks -fuse-ld=lld.
  BIN_MASK="$TMP_DIR/bin_mask_mold"
  mkdir -p "$BIN_MASK"
  cat > "$BIN_MASK/ld.mold" <<'EOF'
#!/bin/sh
echo "not-a-mold-binary 0.0"
exit 0
EOF
  chmod +x "$BIN_MASK/ld.mold"
  PATH="$BIN_MASK:$PATH"
  export PATH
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

echo "=== linux_direct_lld [1/8]: direct ld.lld == driver link, byte for byte ==="
link direct "$TMP_DIR/cas_direct"
if ! grep -q '^\[link\] direct /.*ld\.lld' "$TMP_DIR/direct.err"; then
  # Host driver without `-fuse-ld=lld` support (or a driver this does not model).
  grep -q '^\[link\] direct' "$TMP_DIR/direct.err" && fail "unexpected direct linker"
  if [ "${CI:-}" = "true" ]; then
    cat "$TMP_DIR/direct.err" >&2
    fail "direct ld.lld did not activate in CI"
  fi
  echo "[PASS] linux_direct_lld skipped (host link does not use ld.lld)"
  exit 0
fi
link driver "$TMP_DIR/cas_driver" PION_NO_DIRECT_LD=1
grep -q '^\[link\] direct' "$TMP_DIR/driver.err" && fail "PION_NO_DIRECT_LD=1 linked directly"
cmp -s "$TMP_DIR/direct/app" "$TMP_DIR/driver/app" || fail "direct and driver links differ"
ls "$TMP_DIR"/cas_direct/ccver/lldcmd_*.txt > /dev/null 2>&1 || fail "no cached ld.lld command"
echo "  direct == driver (OK)"

echo "=== linux_direct_lld [2/8]: user libraries go through the driver ==="
mkdir -p "$TMP_DIR/userlib"
PION_CACHE_DIR="$TMP_DIR/cas_direct" PION_CAS_TRACE=1 "$PIONC" build --release -l m -o "$TMP_DIR/userlib/app" "$PKG" \
  2> "$TMP_DIR/userlib.err" || { cat "$TMP_DIR/userlib.err" >&2; fail "userlib build failed"; }
grep -q '^\[link\] direct' "$TMP_DIR/userlib.err" && fail "-l m linked directly"
[ "$("$TMP_DIR/userlib/app")" = "direct 312" ] || fail "userlib: wrong output"
echo "  -l m -> driver (OK)"

echo "=== linux_direct_lld [3/8]: a damaged cached command is re-probed ==="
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

echo "=== linux_direct_lld [4/8]: a driver that drops -fuse-ld=lld is not bypassed ==="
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

echo "=== linux_direct_lld [5/8]: the probe writes nowhere but the cache; TOOLCHAINS bypasses it ==="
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

echo "=== linux_direct_lld [6/8]: stale crt path re-probes & direct failure fails open to driver ==="
# 6a: cached template pointing to a vanished crtbeginS.o (still allowlisted) is
# rejected by the cached-path existence check and re-probed cleanly.
for f in "$TMP_DIR"/cas_direct/ccver/lldcmd_*.txt; do
  sed 's|/[^ ]*crtbeginS\.o|/usr/lib/pion_nonexistent_crtbeginS.o|g' "$f" > "$f.stale" && mv "$f.stale" "$f"
done
sed 's/\[3, 1, 2, 9\]/[3, 1, 2, 8]/' "$PKG/src/main.pion" > "$PKG/src/main.new" && mv "$PKG/src/main.new" "$PKG/src/main.pion"
link stale_missing "$TMP_DIR/cas_direct"
grep -q '^\[link\] direct /.*ld\.lld' "$TMP_DIR/stale_missing.err" || fail "stale missing crt did not re-probe direct"
! grep -q 'pion_nonexistent_crtbeginS.o' "$TMP_DIR"/cas_direct/ccver/lldcmd_*.txt || fail "stale missing crt kept in cache"
link stale_missing_drv "$TMP_DIR/cas_driver3" PION_NO_DIRECT_LD=1
cmp -s "$TMP_DIR/stale_missing/app" "$TMP_DIR/stale_missing_drv/app" || fail "stale missing crt binary differs from driver"

# 6b: cached template pointing to an existing corrupt .o passes fs_exists,
# direct ld.lld fails rc!=0, and pionc unlinks the template and falls back
# transparently to the C driver (fail-open).
BAD_CRT="$TMP_DIR/bad_crt.o"
printf 'not an ELF object\n' > "$BAD_CRT"
for f in "$TMP_DIR"/cas_direct/ccver/lldcmd_*.txt; do
  sed "s|/[^ ]*crtbeginS\.o|$BAD_CRT|g" "$f" > "$f.bad" && mv "$f.bad" "$f"
done
sed 's/\[3, 1, 2, 8\]/[3, 1, 2, 7]/' "$PKG/src/main.pion" > "$PKG/src/main.new" && mv "$PKG/src/main.new" "$PKG/src/main.pion"
link fail_open "$TMP_DIR/cas_direct"
grep -q '^\[link\] direct /.*ld\.lld' "$TMP_DIR/fail_open.err" || fail "fail-open test did not attempt direct link"
! ls "$TMP_DIR"/cas_direct/ccver/lldcmd_*.txt > /dev/null 2>&1 || fail "stale template was not removed on direct link failure"
link fail_open_drv "$TMP_DIR/cas_driver4" PION_NO_DIRECT_LD=1
cmp -s "$TMP_DIR/fail_open/app" "$TMP_DIR/fail_open_drv/app" || fail "fail-open fallback binary differs from driver"
# Subsequent link re-probes cleanly and uses direct ld.lld again.
sed 's/\[3, 1, 2, 7\]/[3, 1, 2, 6]/' "$PKG/src/main.pion" > "$PKG/src/main.new" && mv "$PKG/src/main.new" "$PKG/src/main.pion"
link recovered "$TMP_DIR/cas_direct"
grep -q '^\[link\] direct /.*ld\.lld' "$TMP_DIR/recovered.err" || fail "did not recover direct ld.lld after fail-open"
echo "  stale path re-probed + runtime failure failed open & self-healed (OK)"

echo "=== linux_direct_lld [7/8]: env overrides, PATH shadowing, ccache symlink & c_sources ==="
# 7a: LIBRARY_PATH / CCC_OVERRIDE_OPTIONS / GCC_EXEC_PREFIX / COLLECT_GCC_OPTIONS
# always bypass direct ld.lld (even with a warm cache).
sed 's/\[3, 1, 2, 6\]/[3, 1, 2, 5]/' "$PKG/src/main.pion" > "$PKG/src/main.new" && mv "$PKG/src/main.new" "$PKG/src/main.pion"
mkdir -p "$TMP_DIR/lib_override"
link libpath "$TMP_DIR/cas_direct" LIBRARY_PATH="$TMP_DIR/lib_override"
grep -q '^\[link\] direct' "$TMP_DIR/libpath.err" && fail "LIBRARY_PATH set but linked directly"
link ccc_ovr "$TMP_DIR/cas_direct" CCC_OVERRIDE_OPTIONS="+-v"
grep -q '^\[link\] direct' "$TMP_DIR/ccc_ovr.err" && fail "CCC_OVERRIDE_OPTIONS set but linked directly"

# 7b: Fixed PATH where an earlier directory gains a new ld.lld invalidates the warm template.
P1="$TMP_DIR/path_early"
P2="$TMP_DIR/path_late"
mkdir -p "$P1" "$P2"
CUR_LLD="$(command -v ld.lld)"
ln -s "$CUR_LLD" "$P2/ld.lld"
FIXED_PATH="$P1:$P2:$PATH"
link path_warm "$TMP_DIR/cas_path_shadow" PATH="$FIXED_PATH"
grep -q '^\[link\] direct /.*ld\.lld' "$TMP_DIR/path_warm.err" || fail "path_warm did not link directly"
ln -s "$CUR_LLD" "$P1/ld.lld"
sed 's/\[3, 1, 2, 5\]/[3, 1, 2, 4]/' "$PKG/src/main.pion" > "$PKG/src/main.new" && mv "$PKG/src/main.new" "$PKG/src/main.pion"
link path_shadow "$TMP_DIR/cas_path_shadow" PATH="$FIXED_PATH"
if grep -q "^\[link\] direct $P2/ld\.lld" "$TMP_DIR/path_warm.err"; then
  grep -q "^\[link\] direct $P1/ld\.lld" "$TMP_DIR/path_shadow.err" || {
    cat "$TMP_DIR/path_shadow.err" >&2
    fail "earlier PATH ld.lld did not invalidate warm template"
  }
fi

# 7c: Symlink in a custom directory pointing to a native binary named `ccache`
# is bypassed before probing or caching.
cat > "$TMP_DIR/fake_ccache.c" <<EOF
#include <unistd.h>
int main(int argc, char **argv) {
  (void)argc;
  argv[0] = "$REAL_CC";
  execv("$REAL_CC", argv);
  return 127;
}
EOF
mkdir -p "$TMP_DIR/ccache_target" "$TMP_DIR/custom_bin"
"$REAL_CC" -O1 "$TMP_DIR/fake_ccache.c" -o "$TMP_DIR/ccache_target/ccache"
ln -s "$TMP_DIR/ccache_target/ccache" "$TMP_DIR/custom_bin/gcc"
link ccache_sym "$TMP_DIR/cas_ccache_sym" CC="$TMP_DIR/custom_bin/gcc"
grep -q '^\[link\] direct' "$TMP_DIR/ccache_sym.err" && fail "custom_bin/gcc -> ccache symlink linked directly"
ls "$TMP_DIR"/cas_ccache_sym/ccver/lldcmd_*.txt > /dev/null 2>&1 && fail "custom_bin/gcc -> ccache wrote template"

# 7d: Package with [link].c_sources stays on the C driver path.
CPKG="$TMP_DIR/cstub_pkg"
mkdir -p "$CPKG/src"
cat > "$CPKG/pion.toml" <<'TOML'
[package]
name = "cstub_direct_test"
version = "0.1.0"

[link]
c_sources = ["src/helper.c"]
TOML
cat > "$CPKG/src/helper.c" <<'C'
#include <stdint.h>
int64_t pion_cstub_forty_two(void) { return 42; }
C
cat > "$CPKG/src/main.pion" <<'PION'
extern "C" fn pion_cstub_forty_two() -> Int = "pion_cstub_forty_two"
pub fn main(world : World) -> Unit {
  io_println(world, "cstub " + pion_cstub_forty_two().to_string())
}
PION
mkdir -p "$TMP_DIR/cstub_out"
PION_CACHE_DIR="$TMP_DIR/cas_cstub" PION_CAS_TRACE=1 "$PIONC" build --release -o "$TMP_DIR/cstub_out/app" "$CPKG" \
  2> "$TMP_DIR/cstub.err" || { cat "$TMP_DIR/cstub.err" >&2; fail "c_sources build failed"; }
grep -q '^\[link\] direct' "$TMP_DIR/cstub.err" && fail "[link].c_sources linked directly"
[ "$("$TMP_DIR/cstub_out/app")" = "cstub 42" ] || fail "c_sources wrong output"
echo "  env overrides, PATH shadow, ccache symlink, and c_sources -> OK"

echo "=== linux_direct_lld [8/8]: Clang config file absent->present & edit ==="
REAL_CLANG="$(command -v clang || true)"
if [ -n "$REAL_CLANG" ]; then
  CLBIN="$TMP_DIR/clang_cfg_bin"
  mkdir -p "$CLBIN"
  REAL_CLANG_BIN="$(readlink -f "$REAL_CLANG" 2>/dev/null || echo "$REAL_CLANG")"
  cp "$REAL_CLANG_BIN" "$CLBIN/clang"
  chmod +x "$CLBIN/clang"
  link cl_warm "$TMP_DIR/cas_cl_cfg" CC="$CLBIN/clang"
  if grep -q '^\[link\] direct /.*ld\.lld' "$TMP_DIR/cl_warm.err"; then
    # Now create clang.cfg (absent -> present) with -no-pie; direct-lld must
    # invalidate via directory stamp, detect Configuration file:, and match driver.
    printf -- '-no-pie\n' > "$CLBIN/clang.cfg"
    sed 's/\[3, 1, 2, 4\]/[3, 1, 2, 3]/' "$PKG/src/main.pion" > "$PKG/src/main.new" && mv "$PKG/src/main.new" "$PKG/src/main.pion"
    link cl_cfg_nopie "$TMP_DIR/cas_cl_cfg" CC="$CLBIN/clang"
    grep -q '^\[link\] direct' "$TMP_DIR/cl_cfg_nopie.err" && fail "clang.cfg created but still linked directly"
    link cl_cfg_nopie_drv "$TMP_DIR/cas_cl_cfg_drv1" CC="$CLBIN/clang" PION_NO_DIRECT_LD=1
    cmp -s "$TMP_DIR/cl_cfg_nopie/app" "$TMP_DIR/cl_cfg_nopie_drv/app" || fail "clang.cfg -no-pie binary differs from driver"
    # Edit clang.cfg from -no-pie to -pie and verify parity again.
    printf -- '-pie\n' > "$CLBIN/clang.cfg"
    sed 's/\[3, 1, 2, 3\]/[3, 1, 2, 2]/' "$PKG/src/main.pion" > "$PKG/src/main.new" && mv "$PKG/src/main.new" "$PKG/src/main.pion"
    link cl_cfg_pie "$TMP_DIR/cas_cl_cfg" CC="$CLBIN/clang"
    grep -q '^\[link\] direct' "$TMP_DIR/cl_cfg_pie.err" && fail "clang.cfg -pie linked directly"
    link cl_cfg_pie_drv "$TMP_DIR/cas_cl_cfg_drv2" CC="$CLBIN/clang" PION_NO_DIRECT_LD=1
    cmp -s "$TMP_DIR/cl_cfg_pie/app" "$TMP_DIR/cl_cfg_pie_drv/app" || fail "clang.cfg -pie binary differs from driver"
    echo "  clang.cfg absent->present & edit == driver (OK)"
  else
    echo "  clang did not activate direct ld.lld (skipping clang.cfg subcheck)"
  fi
else
  echo "  clang not installed (skipping clang.cfg subcheck)"
fi
echo "[PASS] linux_direct_lld"
