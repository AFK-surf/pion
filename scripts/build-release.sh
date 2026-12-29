#!/bin/sh
# Build the release toolchain for this host from bootstrap/pionc-seed.ssa.gz:
#   out/qbe[.exe], out/libpionrt.a (code + read-only data gated, benchmarks/example-size.tsv), out/libpionrt_cli.a, out/libpionrt_prof.a
#   (not on Windows) and out/pionc_release[.exe] = seed -> stage 1 (this tree, dev) -> stage 2
#   (this tree, --release, built by scripts/build-pionc-release.sh like every official pionc).
#   out/.release-rev identifies the verified toolchain in a clean checkout.
# The --release compiler then rebuilds itself and must emit bit-identical SSA,
# proving the --release binary behaves exactly like the dev-built compiler.
# Runtime flags match the CI gates: scripts/test-runtime.sh (macOS ARM64),
# scripts/test-linux.sh (Linux x86_64 / aarch64) and scripts/test-windows.sh (MSYS2 UCRT64).
# Usage: sh scripts/build-release.sh   (then: PIONC=out/pionc_release sh scripts/package-release.sh dist)
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR="$ROOT_DIR/out"
mkdir -p "$OUT_DIR"

. "$ROOT_DIR/scripts/toolchain.sh"
rm -f "$OUT_DIR/.release-rev" "$OUT_DIR/pionc_release_unstripped"
start_rev=$(pion_clean_rev) || start_rev=

. "$ROOT_DIR/scripts/python.sh"
pion_python_init
. "$ROOT_DIR/scripts/need-built.sh"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

UNAME_S=$(uname -s)
UNAME_M=$(uname -m)
case "$UNAME_S" in
  MINGW*|MSYS*|CYGWIN*|*_NT-*)
    # MSYS2's runtime reports x86_64 on ARM64 hosts: the toolchain decides.
    . "$ROOT_DIR/scripts/win-arch.sh"
    UNAME_M="$(pion_win_arch "${CC:-}")"
    UNAME_S="MINGW_NT"
    ;;
esac
EXE=""
LINK_LIBS="-lm -lpthread"
SEED_OBJ=0          # 1: `qbe --obj` emits ELF64 directly (no `as`)
SEED_ASFLAGS=""
STAGE1_TARGET=""    # PION_TARGET for the seed-driven stage 1 (seeds may predate host auto-detection)
STAGE1_SPLIT_LINK=0 # 1: the seed's driver cannot link this host, link stage 1 here
UNSTRIPPED_PIONC=""
case "$UNAME_S:$UNAME_M" in
  Darwin:arm64)
    if [ -n "${MACOSX_DEPLOYMENT_TARGET:-}" ]; then
      MACOSX_DEPLOYMENT_TARGET=$(sh "$ROOT_DIR/scripts/macos-version.sh" "$UNAME_M")
      export MACOSX_DEPLOYMENT_TARGET
    fi
    CC="${CC:-clang}"
    QBE_TARGET="arm64_apple"
    ;;
  Linux:x86_64)
    CC="${CC:-cc}"
    QBE_TARGET="amd64_sysv"
    SEED_OBJ=1
    UNSTRIPPED_PIONC="$OUT_DIR/pionc_release_unstripped"
    ;;
  Linux:aarch64|Linux:arm64)
    CC="${CC:-cc}"
    QBE_TARGET="arm64"
    STAGE1_TARGET="arm64"
    ;;
  MINGW_NT:aarch64)
    CC="${CC:-clang}"
    QBE_TARGET="arm64_win"
    EXE=".exe"
    LINK_LIBS="-lm -lws2_32 -Wl,--stack,16777216"
    STAGE1_TARGET="arm64_win"
    STAGE1_SPLIT_LINK=1
    ;;
  MINGW_NT:x86_64)
    if [ -z "${CC:-}" ]; then
      if command -v gcc >/dev/null 2>&1; then CC=gcc; else CC=clang; fi
    fi
    QBE_TARGET="amd64_win"
    EXE=".exe"
    LINK_LIBS="-lm -lws2_32 -Wl,--stack,16777216"
    SEED_ASFLAGS="-Wa,-mbig-obj"
    STAGE1_TARGET="amd64_win"
    STAGE1_SPLIT_LINK=1
    ;;
  *)
    echo "FAIL: unsupported release host $UNAME_S/$UNAME_M" >&2
    exit 1
    ;;
esac

QBE="$OUT_DIR/qbe$EXE"
RT_LIB="$OUT_DIR/libpionrt.a"
RT_CLI_LIB="$OUT_DIR/libpionrt_cli.a"
RT_SIMD_LIB="$OUT_DIR/libpionrt_simd.a"
RELEASE_BIN="$OUT_DIR/pionc_release$EXE"

echo "=== [1/5] QBE ($QBE_TARGET) ==="
"$CC" --version | head -n 1
CC="$CC" sh "$ROOT_DIR/scripts/build-qbe.sh" "$QBE"
need_built build-qbe.sh "$QBE"

echo "=== [2/5] libpionrt.a / libpionrt_cli.a ==="
CC="$CC" sh "$ROOT_DIR/scripts/build-runtime.sh" --out-dir "$OUT_DIR" --cli
need_built build-runtime.sh "$RT_LIB" "$RT_CLI_LIB" "$RT_SIMD_LIB"
LIB_SIZE=$(wc -c < "$RT_LIB" | tr -d ' ')
if [ -z "$EXE" ]; then
  # Every non-Windows release package carries the profiling runtime (package-release.sh requires
  # it); Windows packages build it on demand from share/pion/runtime.
  CC="$CC" sh "$ROOT_DIR/scripts/build-prof-rt.sh" --out-dir "$OUT_DIR"
fi

echo "=== [3/5] Seed: bootstrap/pionc-seed.ssa.gz -> pionc_seed$EXE ==="
gzip -dc "$ROOT_DIR/bootstrap/pionc-seed.ssa.gz" > "$TMP_DIR/seed.ssa"
SEED_BIN="$TMP_DIR/pionc_seed$EXE"
if [ "$SEED_OBJ" -eq 1 ]; then
  "$QBE" -t "$QBE_TARGET" --obj -o "$TMP_DIR/seed.o" "$TMP_DIR/seed.ssa"
else
  "$QBE" -t "$QBE_TARGET" -o "$TMP_DIR/seed.s" "$TMP_DIR/seed.ssa"
  # shellcheck disable=SC2086
  "$CC" $SEED_ASFLAGS -c "$TMP_DIR/seed.s" -o "$TMP_DIR/seed.o"
fi
# shellcheck disable=SC2086
"$CC" "$TMP_DIR/seed.o" "$RT_SIMD_LIB" "$RT_CLI_LIB" $LINK_LIBS -o "$SEED_BIN"
"$SEED_BIN" --version

export PION_QBE="$QBE"
export PION_RT_LIB="$RT_CLI_LIB"
unset PION_TARGET PION_SRC PION_REGISTRY || true
cd "$ROOT_DIR"

echo "=== [4/5] Stage 1: seed -> pionc_s1$EXE (this tree, dev build) ==="
S1_BIN="$TMP_DIR/pionc_s1$EXE"
T0=$(now_ms)
if [ "$STAGE1_SPLIT_LINK" -eq 1 ]; then
  # The seed's driver predates amd64_win linking (no -lws2_32 / --stack): stop at
  # the object and link it here, exactly like scripts/test-windows.sh Stage 3.
  PION_TARGET="$STAGE1_TARGET" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_s1" "$SEED_BIN" build \
    --emit-obj "$TMP_DIR/pionc_s1.o" compiler/src/core compiler/src/cli
  # shellcheck disable=SC2086
  "$CC" "$TMP_DIR/pionc_s1.o" "$RT_SIMD_LIB" "$RT_CLI_LIB" $LINK_LIBS -o "$S1_BIN"
elif [ -n "$STAGE1_TARGET" ]; then
  PION_TARGET="$STAGE1_TARGET" PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_s1" "$SEED_BIN" build \
    -o "$S1_BIN" compiler/src/core compiler/src/cli
else
  PION_NO_PROVENANCE=1 PION_CACHE_DIR="$TMP_DIR/cas_s1" "$SEED_BIN" build \
    -o "$S1_BIN" compiler/src/core compiler/src/cli
fi
T1=$(now_ms)
echo "stage 1: $(( T1 - T0 )) ms, $(wc -c < "$S1_BIN" | tr -d ' ') bytes"
"$S1_BIN" --version

echo "=== [5/5] Stage 2: pionc_s1 --release -> out/pionc_release$EXE, then --release self-rebuild fixed point ==="
# Both builds go through the one official entry (scripts/build-pionc-release.sh): the delivered
# binary keeps the same objects, hence the same link id, as every other official path.
T0=$(now_ms)
if [ -n "$UNSTRIPPED_PIONC" ]; then
  PION_UNSTRIPPED_OUT="$UNSTRIPPED_PIONC" sh "$ROOT_DIR/scripts/build-pionc-release.sh" "$S1_BIN" "$RELEASE_BIN" --ssa "$TMP_DIR/release_a.ssa"
else
  sh "$ROOT_DIR/scripts/build-pionc-release.sh" "$S1_BIN" "$RELEASE_BIN" --ssa "$TMP_DIR/release_a.ssa"
fi
T1=$(now_ms)
echo "pionc_release (+ its SSA): $(( T1 - T0 )) ms, $(wc -c < "$RELEASE_BIN" | tr -d ' ') bytes"
"$RELEASE_BIN" --version
T0=$(now_ms)
sh "$ROOT_DIR/scripts/build-pionc-release.sh" "$RELEASE_BIN" "$TMP_DIR/pionc_release_b$EXE" --ssa "$TMP_DIR/release_b.ssa"
T1=$(now_ms)
echo "pionc_release self-rebuild (+ its SSA): $(( T1 - T0 )) ms"
if ! pion_same_file "$TMP_DIR/release_a.ssa" "$TMP_DIR/release_b.ssa"; then
  echo "FAIL: the --release pionc emits different SSA for compiler/src than the dev stage 1" >&2
  exit 1
fi
echo "[PASS] --release fixed point: stage 1 and pionc_release emit bit-identical --release SSA"
if [ -z "$EXE" ]; then
  # The objects too: the self-rebuilt compiler has the same link id (cache_fp.pionc_semid).
  semid() { PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$TMP_DIR/cas_semid" "$1" doctor --json | tr -d '\r' | sed -n 's/.*"pionc_semid":"\([^"]*\)".*/\1/p'; }
  SEM_A=$(semid "$RELEASE_BIN")
  SEM_B=$(semid "$TMP_DIR/pionc_release_b$EXE")
  if [ -z "$SEM_A" ] || [ "$SEM_A" != "$SEM_B" ]; then
    echo "FAIL: pionc_release and its self-rebuild differ in pionc_semid ('$SEM_A' vs '$SEM_B')" >&2
    exit 1
  fi
  echo "[PASS] pionc_semid fixed point: $SEM_A"
fi

DOC_JSON=$(PION_RT_LIB="$RT_LIB" PION_CACHE_DIR="$TMP_DIR/cas_doc" "$RELEASE_BIN" doctor --json)
printf '%s\n' "$DOC_JSON"
printf '%s' "$DOC_JSON" | grep -q '"ok":true' || {
  echo "FAIL: pionc_release doctor --json is not ok" >&2
  exit 1
}
pion_record_build "$start_rev" "$OUT_DIR/.release-rev" "$RELEASE_BIN" "$QBE"
echo "Release toolchain ready: $RELEASE_BIN, $QBE, $RT_LIB (${LIB_SIZE} B)"
