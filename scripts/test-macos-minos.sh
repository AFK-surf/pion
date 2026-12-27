#!/bin/sh
# Run after verify-all.sh --bootstrap-only, including on PRs that never stage.
set -eu
cd "$(dirname "$0")/.."
check() { python3 scripts/check-macos-minos.py "$@"; }
check 12.0 out/qbe out/pionc2 out/libpionrt.a out/libpionrt_cli.a \
  out/libpionrt_prof.a out/libpionrt_cli_prof.a out/libpionrt_simd.a out/std-c-obj/*/*.o

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Lexicographic comparison would let "12.0" through a "9.0" ceiling.
if check 9.0 out/qbe > "$tmp/log" 2>&1; then
  echo "FAIL: accepted a macOS 12.0 executable with a 9.0 ceiling" >&2
  exit 1
fi
grep -F "out/qbe: minos 12.0 exceeds 9.0" "$tmp/log" >/dev/null || { cat "$tmp/log" >&2; exit 1; }

# A good first member must not hide a newer one, even if no link pulls it in.
echo 'int newer(void) { return 0; }' | MACOSX_DEPLOYMENT_TARGET=13.0 clang -x c -c -o "$tmp/newer.o" -
ar rcs "$tmp/mixed.a" out/pion_rt.o "$tmp/newer.o" out/pion_cli.o
if check 12.0 "$tmp/mixed.a" > "$tmp/log" 2>&1; then
  echo "FAIL: accepted a macOS 13.0 member in a 12.0 archive" >&2
  exit 1
fi
grep -F "mixed.a(newer.o): minos 13.0 exceeds 12.0" "$tmp/log" >/dev/null || { cat "$tmp/log" >&2; exit 1; }
echo "PASS: rejected the newer member of a mixed archive"

# Reproduce an installed toolchain built on a newer host. Stay outside the
# checkout so the missing-source case cannot find ../runtime or ../out.
(
  unset PION_RT_LIB PION_RT_SIMD_LIB PION_SRC PION_QBE PION_RT_EXTRA_CFLAGS
  export MACOSX_DEPLOYMENT_TARGET=12.0 PION_CACHE_DIR="$tmp/cache"
  tc="$tmp/toolchain"
  mkdir -p "$tc/bin" "$tc/lib" "$tc/share/pion" "$tmp/work"
  cp out/pionc2 "$tc/bin/pionc"
  cp out/qbe "$tc/bin/qbe"
  cp -R runtime "$tc/share/pion/"
  rt="$tc/lib/libpionrt.a"
  MACOSX_DEPLOYMENT_TARGET=15.0 clang -c runtime/pion_rt.c -o "$tmp/pion_rt.o"
  ar rcs "$rt" "$tmp/pion_rt.o"
  otool -l "$rt" | grep -q 'minos 15\.0$'
  cd "$tmp/work"
  cat > hello.pion <<'PION'
pub fn main(world : World) -> Int {
  io_println(world, "ok")
  0
}
PION
  mkdir -p app/src
  printf '[package]\nname = "app"\nversion = "0.1.0"\n' > app/pion.toml
  cp hello.pion app/src/main.pion
  build() { "$tc/bin/pionc" build -o hello "$1" 2> "$tmp/err"; }
  clean_link() {
    build "$1" || { cat "$tmp/err" >&2; exit 1; }
    if grep -Ei 'ld:.*(newer|built for|built.*version|was built)' "$tmp/err"; then exit 1; fi
    [ "$(./hello)" = ok ]
  }
  reject() {
    if build "$1"; then echo "FAIL: accepted $rt for $1" >&2; exit 1; fi
    for text in E_MACOS_MINOS_MISMATCH "$rt" 15.0 12.0 scripts/build-runtime.sh "$2"; do
      grep -Fq "$text" "$tmp/err" || { cat "$tmp/err" >&2; exit 1; }
    done
  }
  # The workspace triggers the cold rebuild. Both paths must reuse it.
  clean_link app
  otool -l hello | grep -q 'minos 12\.0$'
  "$tc/bin/pionc" diag deps hello --max-macos 12.0
  set -- "$PION_CACHE_DIR"/obj/pion_rt_*_apple_*.a
  [ "$#" = 1 ] && [ -s "$1" ] || exit 1
  otool -l "$1" | grep -q 'minos 12\.0$'
  ln "$1" "$tmp/first.a"
  rm hello
  clean_link hello.pion
  clean_link app
  [ "$1" -ef "$tmp/first.a" ] || exit 1
  mv "$tc/share/pion/runtime" "$tmp/hidden"
  reject app PION_SRC
  reject hello.pion PION_SRC
  "$tc/bin/pionc" build --emit-obj hello.o hello.pion
  export PION_RT_LIB="$rt"
  reject app 'unset PION_RT_LIB'
  reject hello.pion 'unset PION_RT_LIB'
  export PION_RT_LIB="$tc/lib/libpionrt_cli.a"
  cp "$rt" "$PION_RT_LIB"
  build hello.pion || { cat "$tmp/err" >&2; exit 1; }
  echo "PASS: macOS workspace and single-file runtime rebuild, warm CAS, missing source, override and CLI exemption"
)
