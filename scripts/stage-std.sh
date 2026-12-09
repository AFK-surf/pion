#!/bin/sh
# Copy the standard library that `{ std = true }` dependencies resolve in into
# a toolchain layout: every `std/<pkg>/` holding a `pion.toml`, with its
# `pion.toml`, sources and native `csrc/`, but without `e2e/` directories,
# `*_test.pion` files, test-only C fixtures (`csrc/*_test_*`, linked only by
# `[link.test.*]` when the package's own tests run) and `.DS_Store`. The destination is replaced, so no stale file survives.
#   sh scripts/stage-std.sh <src_std_dir> <dst_dir>   (dst: <prefix>/share/pion/std)
set -eu

[ $# -eq 2 ] || { echo "usage: sh scripts/stage-std.sh <src_std_dir> <dst_dir>" >&2; exit 2; }
SRC="$1"
DST="$2"
[ -d "$SRC" ] || { echo "FAIL: standard library directory not found: $SRC" >&2; exit 1; }

rm -rf "$DST"
mkdir -p "$DST"
N=0
for PKG_DIR in "$SRC"/*/; do
  PKG_DIR="${PKG_DIR%/}"
  [ -f "$PKG_DIR/pion.toml" ] || continue
  PKG="$(basename -- "$PKG_DIR")"
  # The file list goes through a temporary file, not a pipe, so a failing
  # `find` fails the script under `set -e`.
  LIST="$DST/.stage-std.list"
  (cd "$PKG_DIR" && find . -name e2e -type d -prune -o -type f ! -name '*_test.pion' ! -name '*_test_*' ! -name '.DS_Store' -print) > "$LIST"
  while IFS= read -r REL; do
    REL="${REL#./}"
    mkdir -p "$DST/$PKG/$(dirname -- "$REL")"
    cp "$PKG_DIR/$REL" "$DST/$PKG/$REL"
  done < "$LIST"
  rm -f "$LIST"
  N=$((N + 1))
done
[ "$N" -gt 0 ] || { echo "FAIL: no standard library packages in $SRC" >&2; exit 1; }
