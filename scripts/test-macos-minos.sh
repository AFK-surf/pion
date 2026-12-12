#!/bin/sh
# Run after verify-all.sh --bootstrap-only, including on PRs that never stage.
set -eu
cd "$(dirname "$0")/.."
check() { python3 scripts/check-macos-minos.py "$@"; }
check 12.0 out/qbe out/pionc2 out/libpionrt.a out/libpionrt_cli.a \
  out/libpionrt_prof.a out/libpionrt_cli_prof.a out/libpionrt_simd.a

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
