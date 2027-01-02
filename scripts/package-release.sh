#!/bin/sh
# Assemble, package, and self-test a relocatable Pion toolchain archive:
#   pion-<version>-<os>-<arch>/{bin/{pionc,qbe},lib/libpionrt.a,share/pion/{pion_wasm_rt.mjs,runtime/pion_rt.{c,h},std/<pkg>/,licenses/QBE-LICENSE},README.md,LICENSE,THIRD_PARTY_NOTICES.md}
# With PION_PACKAGE_COMMIT=<40-hex SHA> (scripts/ci-toolchain.py's per-commit packages) the
# package also holds pion-package.json: {"commit": <sha>, "platform": "<os>-<arch>", "version": ...},
# which setup-pion's fetch checks against the commit and platform it asked for.
# Usage: sh scripts/package-release.sh [out_dir]
# PION_MACOS_MINOS_MAX: require a macOS deployment version at most this high
# on the unpacked toolchain and the demo it links (mandatory for official builds).
# On Linux nothing in the package may need a glibc newer than GLIBC_MAX.
set -eu

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR="$ROOT_DIR/out"
DIST_DIR="${1:-$ROOT_DIR/dist}"
VERSION="${PION_VERSION:-0.4.11}"
PACKAGE_COMMIT="${PION_PACKAGE_COMMIT:-}"
if [ -n "$PACKAGE_COMMIT" ] && ! printf '%s\n' "$PACKAGE_COMMIT" | grep -Eq '^[0-9a-f]{40}$'; then
  echo "error: invalid PION_PACKAGE_COMMIT (expected a lower-case 40-hex SHA): $PACKAGE_COMMIT" >&2
  exit 1
fi

case "$VERSION" in
  ""|*[!0-9A-Za-z.-]*)
    echo "error: invalid PION_VERSION (must be single-line ASCII semver): $VERSION" >&2
    exit 1
    ;;
esac
if ! printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$'; then
  echo "error: invalid PION_VERSION (expected X.Y.Z or X.Y.Z-pre): $VERSION" >&2
  exit 1
fi

UNAME_S=$(uname -s)
UNAME_M=$(uname -m)
EXE_EXT=""
IS_WIN=0
case "$UNAME_S" in
  Darwin) OS_NAME="darwin" ;;
  Linux)  OS_NAME="linux" ;;
  MINGW*|MSYS*|CYGWIN*|*_NT-*)
    OS_NAME="windows"; EXE_EXT=".exe"; IS_WIN=1
    # MSYS2's runtime reports x86_64 on ARM64 hosts: the toolchain decides.
    . "$ROOT_DIR/scripts/win-arch.sh"
    UNAME_M="$(pion_win_arch "${CC:-}")"
    ;;
  *) echo "FAIL: unsupported OS $UNAME_S" >&2; exit 1 ;;
esac

case "$UNAME_M" in
  arm64|aarch64) ARCH_NAME="arm64" ;;
  x86_64|amd64)  ARCH_NAME="x86_64" ;;
  riscv64)       ARCH_NAME="riscv64" ;;
  *) echo "FAIL: unsupported arch $UNAME_M" >&2; exit 1 ;;
esac

. "$ROOT_DIR/scripts/toolchain.sh"
RELEASE_BIN="$OUT_DIR/pionc_release${EXE_EXT}"
if ! PIONC_BIN=$(pion_select package) || [ ! -f "$PIONC_BIN" ]; then
  echo "FAIL: no suitable pionc in $OUT_DIR (run scripts/build-release.sh or set PIONC=...)" >&2
  exit 1
fi

QBE_BIN="${PION_QBE:-$OUT_DIR/qbe${EXE_EXT}}"
if [ ! -f "$QBE_BIN" ] && [ -f "$OUT_DIR/qbe" ]; then
  QBE_BIN="$OUT_DIR/qbe"
fi
RT_LIB="${PION_RT_LIB:-$OUT_DIR/libpionrt.a}"
case "${PION_RT_SIMD_LIB:-}" in
  ""|0|none) RT_SIMD_LIB="$OUT_DIR/libpionrt_simd.a" ;;
  *) RT_SIMD_LIB="$PION_RT_SIMD_LIB" ;;
esac
RT_PROF_LIB="${PION_RT_PROF_LIB:-$OUT_DIR/libpionrt_prof.a}"
WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
WASM_WEB_RT="$ROOT_DIR/runtime/pion_wasm_rt_web.mjs"
RT_C="$ROOT_DIR/runtime/pion_rt.c"
MATH_C="$ROOT_DIR/runtime/pion_math.c"
BUDGET_C="$ROOT_DIR/runtime/pion_budget_stub.c"
RT_H="$ROOT_DIR/runtime/pion_rt.h"
PROF_C="$ROOT_DIR/runtime/pion_prof.c"
PROF_H="$ROOT_DIR/runtime/pion_prof.h"
LICENSE_FILE="$ROOT_DIR/LICENSE"
NOTICES_FILE="$ROOT_DIR/THIRD_PARTY_NOTICES.md"
QBE_LICENSE="$ROOT_DIR/vendor/qbe/LICENSE"

for req in "$QBE_BIN" "$RT_LIB" "$WASM_RT" "$WASM_WEB_RT" "$RT_C" "$MATH_C" "$BUDGET_C" "$RT_H" "$PROF_C" "$PROF_H" "$LICENSE_FILE" "$NOTICES_FILE" "$QBE_LICENSE"; do
  if [ ! -s "$req" ]; then
    echo "FAIL: missing or empty required release file: $req" >&2
    exit 1
  fi
done

PKG_NAME="pion-${VERSION}-${OS_NAME}-${ARCH_NAME}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

STAGE="$TMP_DIR/$PKG_NAME"
mkdir -p "$STAGE/bin" "$STAGE/lib" "$STAGE/share/pion/runtime" "$STAGE/share/pion/licenses"
cp "$PIONC_BIN" "$STAGE/bin/pionc${EXE_EXT}"
cp "$QBE_BIN" "$STAGE/bin/qbe${EXE_EXT}"
chmod +x "$STAGE/bin/pionc${EXE_EXT}" "$STAGE/bin/qbe${EXE_EXT}"
cp "$RT_LIB" "$STAGE/lib/libpionrt.a"
if [ -s "$RT_SIMD_LIB" ]; then
  cp "$RT_SIMD_LIB" "$STAGE/lib/libpionrt_simd.a"
fi
# The profiling runtime (`--profile`, SPEC.md §5.9) is part of every non-Windows package
# (scripts/build-release.sh builds it); Windows packages carry its sources in share/pion/runtime
# and `--profile` builds it on demand there (a C compiler is needed).
if [ -s "$RT_PROF_LIB" ]; then
  cp "$RT_PROF_LIB" "$STAGE/lib/libpionrt_prof.a"
elif [ "$IS_WIN" -eq 0 ]; then
  echo "FAIL: missing or empty $RT_PROF_LIB (sh scripts/build-prof-rt.sh --out-dir <out> builds it)" >&2
  exit 1
fi
cp "$WASM_RT" "$STAGE/share/pion/pion_wasm_rt.mjs"
cp "$WASM_WEB_RT" "$STAGE/share/pion/pion_wasm_rt_web.mjs"
cp "$RT_C" "$STAGE/share/pion/runtime/pion_rt.c"
cp "$MATH_C" "$STAGE/share/pion/runtime/pion_math.c"
cp "$BUDGET_C" "$STAGE/share/pion/runtime/pion_budget_stub.c"
if [ -f "$ROOT_DIR/runtime/pion_musl_x64_mem.c" ]; then
  cp "$ROOT_DIR/runtime/pion_musl_x64_mem.c" "$STAGE/share/pion/runtime/pion_musl_x64_mem.c"
fi
cp "$RT_H" "$STAGE/share/pion/runtime/pion_rt.h"
cp "$PROF_C" "$STAGE/share/pion/runtime/pion_prof.c"
cp "$PROF_H" "$STAGE/share/pion/runtime/pion_prof.h"
if [ -f "$ROOT_DIR/runtime/pion_simd.c" ]; then
  cp "$ROOT_DIR/runtime/pion_simd.c" "$STAGE/share/pion/runtime/pion_simd.c"
fi
for _simd_src in pion_simd_strip.c pion_simd_f32.c pion_simd_bytes.c pion_simd_crc32.c pion_simd_crc32c.c pion_simd_blake3.c pion_simd_teddy.c pion_simd_csv.c; do
  if [ -f "$ROOT_DIR/runtime/$_simd_src" ]; then
    cp "$ROOT_DIR/runtime/$_simd_src" "$STAGE/share/pion/runtime/$_simd_src"
  fi
done
# Standard library for `{ std = true }` dependencies (sources + csrc, no tests).
sh "$ROOT_DIR/scripts/stage-std.sh" "$ROOT_DIR/std" "$STAGE/share/pion/std"
# Precompiled production std C objects + manifest (zero-cc cold std builds; falls back to cc on any mismatch).
# PION_STD_C_OBJS: a `<target>/` directory of them already built from this tree, as PION_RT_LIB names a runtime.
if [ -n "${PION_STD_C_OBJS:-}" ]; then
  mkdir -p "$STAGE/lib/std-c-obj"
  cp -R "$PION_STD_C_OBJS" "$STAGE/lib/std-c-obj/"
else
  sh "$ROOT_DIR/scripts/build-std-c-objs.sh" --out-dir "$STAGE"
fi
cp "$QBE_LICENSE" "$STAGE/share/pion/licenses/QBE-LICENSE"
[ -f "$ROOT_DIR/README.md" ] && cp "$ROOT_DIR/README.md" "$STAGE/README.md"
cp "$LICENSE_FILE" "$STAGE/LICENSE"
cp "$NOTICES_FILE" "$STAGE/THIRD_PARTY_NOTICES.md"
if [ -n "$PACKAGE_COMMIT" ]; then
  printf '{"commit":"%s","platform":"%s","version":"%s"}\n' "$PACKAGE_COMMIT" "$OS_NAME-$ARCH_NAME" "$VERSION" > "$STAGE/pion-package.json"
fi

mkdir -p "$DIST_DIR"
DIST_ABS=$(CDPATH='' cd -- "$DIST_DIR" && pwd)

. "$ROOT_DIR/scripts/python.sh"
pion_python_init
ARCHIVE="$DIST_ABS/${PKG_NAME}.tar.gz"
if [ "$IS_WIN" -eq 1 ]; then ARCHIVE="$DIST_ABS/${PKG_NAME}.zip"; fi
rm -f "$ARCHIVE"
# Build entries from the release layout. Native Windows stat() does not
# reliably expose exec bits, and checkout permissions vary with umask.
(cd "$TMP_DIR" && "$PION_PY3" - "$PKG_NAME" "$ARCHIVE" <<'PYEOF'
import gzip, os, sys, tarfile, time, zipfile
from pathlib import Path

root, out = sys.argv[1:]
epoch = int(os.environ.get("SOURCE_DATE_EPOCH") or "0")
if epoch < 0:
    sys.exit("SOURCE_DATE_EPOCH must be non-negative")


def entries(path):
    if path.is_symlink():
        sys.exit(f"symlink in release archive: {path}")
    yield path
    if path.is_dir():
        for child in path.iterdir():
            yield from entries(child)


paths = sorted(entries(Path(root)), key=lambda p: p.as_posix())


def mode(path):
    return 0o755 if path.is_dir() or path.parent == Path(root, "bin") else 0o644


# For byte-identical ZIP and gzip output, pin the exact zlib implementation
# and version. The same level and even the same library family are insufficient.
if out.endswith(".zip"):
    # DOS dates start at 1980-01-01 and use two-second resolution.
    stamp = time.gmtime(max(epoch, 315532800))[:6]
    with zipfile.ZipFile(out, "w") as z:
        for path in paths:
            if path.is_dir():
                continue
            info = zipfile.ZipInfo(path.as_posix(), stamp)
            info.create_system = 3
            info.external_attr = (0o100000 | mode(path)) << 16
            z.writestr(info, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED, compresslevel=6)
else:
    # gzip -n semantics, with no original filename and zero mtime.
    with open(out, "wb") as raw, gzip.GzipFile(filename="", mode="wb", fileobj=raw,
                                               mtime=0, compresslevel=6) as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for path in paths:
                info = tarfile.TarInfo(path.as_posix())
                info.mode = mode(path)
                info.mtime = epoch
                info.uid = info.gid = 0
                info.uname = info.gname = ""
                if path.is_dir():
                    info.type = tarfile.DIRTYPE
                    tar.addfile(info)
                else:
                    info.size = path.stat().st_size
                    with path.open("rb") as f:
                        tar.addfile(info, f)
PYEOF
)

SHA_FILE="${ARCHIVE}.sha256"
if command -v shasum >/dev/null 2>&1; then
  (cd "$DIST_ABS" && shasum -a 256 "$(basename -- "$ARCHIVE")" > "$SHA_FILE")
else
  (cd "$DIST_ABS" && sha256sum "$(basename -- "$ARCHIVE")" > "$SHA_FILE")
fi

# --- Mandatory zero-env relocatable self-check --------------------------------
VERIFY_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR" "$VERIFY_DIR"' EXIT

if [ "$IS_WIN" -eq 1 ]; then
  "$PION_PY3" -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    zf.extractall(sys.argv[2])
' "$ARCHIVE" "$VERIFY_DIR"
else
  tar -xzf "$ARCHIVE" -C "$VERIFY_DIR"
fi

EXTRACTED="$VERIFY_DIR/$PKG_NAME"
if [ -n "$PACKAGE_COMMIT" ] && ! grep -q "\"commit\":\"$PACKAGE_COMMIT\"" "$EXTRACTED/pion-package.json" 2>/dev/null; then
  echo "FAIL: pion-package.json missing or not naming $PACKAGE_COMMIT in the archive" >&2
  exit 1
fi
for lic in \
  "$EXTRACTED/LICENSE" \
  "$EXTRACTED/THIRD_PARTY_NOTICES.md" \
  "$EXTRACTED/share/pion/licenses/QBE-LICENSE"; do
  if [ ! -s "$lic" ]; then
    echo "FAIL: missing or empty license file in archive: $lic" >&2
    exit 1
  fi
done

MINOS_MAX=""
if [ "$OS_NAME" = darwin ] && [ -n "${PION_MACOS_MINOS_MAX:-}" ]; then
  MINOS_MAX="$PION_MACOS_MINOS_MAX"
  (cd "$EXTRACTED" && python3 "$ROOT_DIR/scripts/check-macos-minos.py" "$MINOS_MAX" bin/* lib/libpionrt*.a lib/std-c-obj/*/*.o)
fi

# Linux: the programs have to start, and the archives to link, where glibc is older than
# here, and nothing else tells when they do not: with _GNU_SOURCE the headers of glibc 2.38
# turn `strtol` into a function that no older one has. 2.34 is as low as a build on a newer
# glibc gets (scripts/build-std-c-objs.sh checks the objects of std for the same).
GLIBC_MAX=2.34
if [ "$OS_NAME" = linux ]; then
  echo 'int main(void) { return 0; }' > "$VERIFY_DIR/whole.c"
  for lib in "$EXTRACTED"/lib/libpionrt*.a; do
    # An archive does not say of which version a function is: link all that is in it.
    ${CC:-cc} "$VERIFY_DIR/whole.c" -Wl,--whole-archive "$lib" -Wl,--no-whole-archive \
      -Wl,--unresolved-symbols=ignore-in-object-files -lm -lpthread -ldl -o "$VERIFY_DIR/$(basename "$lib").whole"
  done
  for f in "$EXTRACTED"/bin/* "$VERIFY_DIR"/*.whole; do
    if ! "$EXTRACTED/bin/pionc" diag deps "$f" --max-glibc "$GLIBC_MAX" > "$VERIFY_DIR/deps.out" 2>&1; then
      cat "$VERIFY_DIR/deps.out" >&2
      newer=$(sed -n 's/.*glibc_too_new: \([^ ]*\).*/\1/p' "$VERIFY_DIR/deps.out")
      [ -z "$newer" ] || nm -D "$f" | grep -F "@$newer" >&2 || true
      echo "FAIL: ${f#"$VERIFY_DIR/"} needs a newer glibc than $GLIBC_MAX" >&2
      exit 1
    fi
  done
  echo "Linux programs and archives need no glibc newer than $GLIBC_MAX"
  if [ "$ARCH_NAME" = x86_64 ]; then
    if [ -n "${PION_UNSTRIPPED_PIONC:-}" ]; then
      # Pair stripped bin/pionc with its unstripped build so read-only/code sections are
      # verified byte-equal and disassembly is scanned against exact symbol boundaries.
      set -- --unstripped-pair "$EXTRACTED/bin/pionc=$PION_UNSTRIPPED_PIONC"
      for f in "$EXTRACTED"/bin/*; do
        [ "$f" = "$EXTRACTED/bin/pionc" ] && continue
        set -- "$@" "$f"
      done
      "$PION_PY3" -S "$ROOT_DIR/scripts/check-x86-64-baseline.py" \
        "$@" \
        "$EXTRACTED"/lib/libpionrt*.a \
        "$EXTRACTED"/lib/std-c-obj/*/*.o
    elif ! LC_ALL=C readelf -sW "$EXTRACTED/bin/pionc" 2>/dev/null | grep -q "Symbol table '\.symtab'"; then
      echo "NOTE: bin/pionc is stripped and PION_UNSTRIPPED_PIONC is unset; checking ELF notes only on bin/pionc and full disassembly on remaining artifacts" >&2
      set -- --notes-only "$EXTRACTED/bin/pionc"
      for f in "$EXTRACTED"/bin/*; do
        [ "$f" = "$EXTRACTED/bin/pionc" ] && continue
        set -- "$@" "$f"
      done
      "$PION_PY3" -S "$ROOT_DIR/scripts/check-x86-64-baseline.py" \
        "$@" \
        "$EXTRACTED"/lib/libpionrt*.a \
        "$EXTRACTED"/lib/std-c-obj/*/*.o
    else
      "$PION_PY3" -S "$ROOT_DIR/scripts/check-x86-64-baseline.py" \
        "$EXTRACTED"/bin/* \
        "$EXTRACTED"/lib/libpionrt*.a \
        "$EXTRACTED"/lib/std-c-obj/*/*.o
    fi
  fi
fi

# Windows: the shipped executables may import only Windows system DLLs (no
# libgcc_s_seh-1.dll / libwinpthread-1.dll / libstdc++-6.dll from MinGW).
if [ "$IS_WIN" -eq 1 ]; then
  if command -v objdump >/dev/null 2>&1; then
    for exe in pionc.exe qbe.exe; do
      DLLS=$(objdump -p "$EXTRACTED/bin/$exe" | tr -d '\r' | sed -n 's/^[[:space:]]*DLL Name:[[:space:]]*//p')
      if [ -z "$DLLS" ]; then
        echo "FAIL: objdump found no DLL imports in $exe" >&2
        exit 1
      fi
      for dll in $DLLS; do
        case "$(printf '%s' "$dll" | LC_ALL=C tr '[:upper:]' '[:lower:]')" in
          kernel32.dll|ws2_32.dll|advapi32.dll|ntdll.dll|msvcrt.dll|ucrtbase.dll|api-ms-win-*.dll|\
          crypt32.dll|secur32.dll|bcrypt.dll|user32.dll|shell32.dll|ole32.dll|shlwapi.dll|userenv.dll) ;;
          *)
            echo "FAIL: $exe imports non-system DLL $dll (all imports: $DLLS)" >&2
            exit 1
            ;;
        esac
      done
      echo "$exe imports only system DLLs: $DLLS"
    done
  elif [ "${PION_REQUIRE_DLL_CHECK:-0}" = "1" ]; then
    echo "FAIL: PION_REQUIRE_DLL_CHECK=1 but objdump not found" >&2
    exit 1
  else
    echo "NOTE: objdump not found; skipped the Windows system-DLL import check" >&2
  fi
fi

WORK="$VERIFY_DIR/work"
mkdir -p "$WORK"

(
  unset PION_QBE PION_RT_LIB PION_RT_SIMD_LIB PION_RT_PROF_LIB PION_WASM_RT PION_SRC PION_TARGET PION_REGISTRY || true
  if [ "$IS_WIN" -eq 1 ] && command -v cygpath >/dev/null 2>&1; then
    BASE_VERIFY_DIR="$(cygpath -m "$VERIFY_DIR")"
  else
    BASE_VERIFY_DIR="$VERIFY_DIR"
  fi
  # Keep doctor --json isolated from any host ~/.cache/pion (each parallel
  # sub-check below overrides PION_CACHE_DIR with its own empty directory).
  export PION_CACHE_DIR="$BASE_VERIFY_DIR/cas"
  WASM_OUT="$BASE_VERIFY_DIR/demo.wasm"
  export PATH="$EXTRACTED/bin:$PATH"
  cd "$WORK"

  # The archive name must not claim a release the packaged compiler does not
  # report: X.Y.Z of PION_VERSION (any -pre suffix aside) == `pionc --version`.
  VER_JSON=$(pionc --version --json | tr -d '\r')
  PIONC_VER=$(printf '%s' "$VER_JSON" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
  CORE_VER=$(printf '%s\n' "$VERSION" | grep -Eo '^[0-9]+\.[0-9]+\.[0-9]+')
  if [ "$PIONC_VER" != "$CORE_VER" ]; then
    echo "FAIL: PION_VERSION=$VERSION but the packaged pionc reports version '$PIONC_VER' ($VER_JSON); bump the compiler version first" >&2
    exit 1
  fi

  DOC_JSON=$(pionc doctor --json)
  printf '%s' "$DOC_JSON" | grep -q '"ok":true' || {
    echo "FAIL: packaged pionc doctor failed: $DOC_JSON" >&2
    exit 1
  }
  # Its CAS keys use the semantic fingerprint (SPEC.md §6 "Compiler Fingerprint"), so caches
  # are shared with every other official build of this commit; Windows keys on the image.
  if [ "$IS_WIN" -eq 0 ] && ! printf '%s' "$DOC_JSON" | grep -q '"cache_fp":{"mode":"semantic"'; then
    echo "FAIL: packaged pionc's cache_fp.mode is not semantic: $DOC_JSON" >&2
    exit 1
  fi

  # Run the three independent zero-env self-checks concurrently, each with its
  # own working directory and PION_CACHE_DIR, then report in fixed order.
  mkdir -p "$WORK/demo_ws" "$WORK/democli_ws" "$WORK/stdfs_ws/stdfs/src"
  cat > "$WORK/stdfs_ws/stdfs/pion.toml" <<'EOF'
[package]
name = "stdfs"
version = "0.1.0"

[dependencies]
fs = { std = true }
EOF
  cat > "$WORK/stdfs_ws/stdfs/src/main.pion" <<'EOF'
import "fs"
fn main(world : World) -> Unit {
  match fs::open_dir(world, ".") {
    Ok(d) => { let _ = fs::dir_close(world, d) }
    Err(_) => panic("open_dir failed")
  }
}
EOF

  DEMO_PID=""
  DEMOCLI_PID=""
  STDFS_PID=""
  stop_checks() {
    for _p in "$DEMO_PID" "$DEMOCLI_PID" "$STDFS_PID"; do
      [ -n "$_p" ] && kill "$_p" 2>/dev/null || true
    done
    for _p in "$DEMO_PID" "$DEMOCLI_PID" "$STDFS_PID"; do
      [ -n "$_p" ] && wait "$_p" 2>/dev/null || true
    done
  }
  trap 'stop_checks' EXIT
  trap 'stop_checks; exit 130' INT
  trap 'stop_checks; exit 143' TERM

  (
    set -eu
    export PION_CACHE_DIR="$BASE_VERIFY_DIR/cas_demo"
    cd "$WORK/demo_ws"
    pionc init demo >/dev/null
    cd demo
    CHK_JSON=$(pionc check)
    printf '%s' "$CHK_JSON" | grep -q '"ok":true' || {
      echo "FAIL: packaged pionc check failed: $CHK_JSON" >&2
      exit 1
    }

    if [ -n "$MINOS_MAX" ]; then
      export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-$MINOS_MAX}"
      # Keep the linked image for inspection. A successful ld can still warn
      # about a newer input without raising the output's own deployment target.
      if ! pionc build -o "$VERIFY_DIR/demo" > "$VERIFY_DIR/link.log" 2>&1 ||
         grep -Eiq 'built for .*newer|built for .*than being linked' "$VERIFY_DIR/link.log"; then
        cat "$VERIFY_DIR/link.log" >&2
        echo "FAIL: packaged demo link for macOS $MACOSX_DEPLOYMENT_TARGET" >&2
        exit 1
      fi
      python3 "$ROOT_DIR/scripts/check-macos-minos.py" "$MINOS_MAX" "$VERIFY_DIR/demo"
      "$VERIFY_DIR/demo" >/dev/null
    else
      pionc run >/dev/null
    fi
    pionc build --target wasm32 -o "$WASM_OUT"
    if [ ! -s "$VERIFY_DIR/demo.wasm" ]; then
      echo "FAIL: packaged pionc build --target wasm32 produced no output" >&2
      exit 1
    fi
  ) > "$VERIFY_DIR/check_demo.log" 2>&1 &
  DEMO_PID=$!

  # The archive's share/pion/std resolves `{ std = true }` (json + os, with os's csrc).
  (
    set -eu
    export PION_CACHE_DIR="$BASE_VERIFY_DIR/cas_democli"
    cd "$WORK/democli_ws"
    pionc init --template cli democli >/dev/null
    CLI_VER=$(pionc run democli -- --version --json | tr -d '\r')
    if [ "$CLI_VER" != '{"version":"0.1.0"}' ]; then
      echo "FAIL: packaged pionc init --template cli did not run against share/pion/std: $CLI_VER" >&2
      exit 1
    fi
  ) > "$VERIFY_DIR/check_democli.log" 2>&1 &
  DEMOCLI_PID=$!

  # Verify empty-cache std/fs build hits prebuilt std C `.o` without calling cc on fs_posix.c.
  (
    set -eu
    cd "$WORK/stdfs_ws"
    (
      unset CC PION_CC PION_ZIG CFLAGS CPATH C_INCLUDE_PATH OBJC_INCLUDE_PATH INCLUDE EXTERNAL_INCLUDE COMPILER_PATH SDKROOT GCC_EXEC_PREFIX CCC_OVERRIDE_OPTIONS CL _CL_ MACOSX_DEPLOYMENT_TARGET PION_CSTUB_HASH_SYS_HDRS PION_NO_PREBUILT_STD_C || true
      PION_CACHE_DIR="$BASE_VERIFY_DIR/cas_stdfs" PION_CAS_TRACE=1 pionc build -o "$BASE_VERIFY_DIR/stdfs" "$WORK/stdfs_ws/stdfs" > "$VERIFY_DIR/stdfs.out" 2> "$VERIFY_DIR/stdfs.trace"
    ) || {
      cat "$VERIFY_DIR/stdfs.out" "$VERIFY_DIR/stdfs.trace" >&2
      echo "FAIL: packaged pionc std/fs prebuilt check build failed" >&2
      exit 1
    }
    FS_C="fs_posix.c"
    if [ "$IS_WIN" -eq 1 ]; then FS_C="fs_win.c"; fi
    if ! grep -Fq "${FS_C} PREBUILT key=" "$VERIFY_DIR/stdfs.trace" || grep -Fq "${FS_C} MISS " "$VERIFY_DIR/stdfs.trace"; then
      cat "$VERIFY_DIR/stdfs.trace" >&2
      echo "FAIL: packaged pionc did not hit prebuilt ${FS_C} on empty cache" >&2
      exit 1
    fi
  ) > "$VERIFY_DIR/check_stdfs.log" 2>&1 &
  STDFS_PID=$!

  DEMO_RC=0
  wait "$DEMO_PID" || DEMO_RC=$?
  DEMO_PID=""
  DEMOCLI_RC=0
  wait "$DEMOCLI_PID" || DEMOCLI_RC=$?
  DEMOCLI_PID=""
  STDFS_RC=0
  wait "$STDFS_PID" || STDFS_RC=$?
  STDFS_PID=""

  FAIL=0
  for _item in "demo:$DEMO_RC:$VERIFY_DIR/check_demo.log" \
               "democli:$DEMOCLI_RC:$VERIFY_DIR/check_democli.log" \
               "stdfs:$STDFS_RC:$VERIFY_DIR/check_stdfs.log"; do
    _name=${_item%%:*}
    _rest=${_item#*:}
    _rc=${_rest%%:*}
    _log=${_rest#*:}
    if [ "$_rc" -ne 0 ]; then
      echo "=== FAIL: packaged self-check $_name (exit $_rc) ===" >&2
      cat "$_log" >&2 || true
      FAIL=1
    elif [ -s "$_log" ]; then
      cat "$_log"
    fi
  done
  [ "$FAIL" -eq 0 ] || exit 1
)

echo "Packaged and self-checked: $ARCHIVE"
cat "$SHA_FILE"
