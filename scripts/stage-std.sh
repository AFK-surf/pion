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
# Collect the eligible packages before walking them. Keep the list on
# disk so a failing find cannot be masked by the consumer of a pipeline.
DST="$(CDPATH= cd -- "$DST" && pwd -P)"
LIST="$DST/.stage-std.list"
trap 'rm -f "$LIST" "$LIST.err" "$LIST.tar"' EXIT
CDPATH= cd -- "$SRC"
set --
for PKG_DIR in ./*/; do
  [ -f "${PKG_DIR}pion.toml" ] || continue
  set -- "$@" "${PKG_DIR%/}"
done
[ "$#" -gt 0 ] || { echo "FAIL: no standard library packages in $SRC" >&2; exit 1; }

# macOS ships BSD cpio. Its pass-through mode creates parent directories
# and copies all files in one process, including names with newlines.
PRINT=-print
if [ "$(uname -s)" = Darwin ]; then PRINT=-print0; fi
find -H "$@" -name e2e -type d -prune -o -type f ! -name '*_test.pion' ! -name '*_test_*' ! -name '.DS_Store' "$PRINT" > "$LIST"
if [ "$PRINT" = -print0 ]; then
  # BSD cpio can report a skipped file on stderr and still exit zero.
  # In quiet mode a successful pass has no diagnostics.
  if ! /usr/bin/cpio -0pd --quiet "$DST" < "$LIST" 2> "$LIST.err" || [ -s "$LIST.err" ]; then
    cat "$LIST.err" >&2
    rm -f "$LIST" "$LIST.err"
    exit 1
  fi
  rm -f "$LIST.err"
else
  # One archive pass instead of a mkdir + cp per file: on Windows each of those
  # ~150 processes is an MSYS2 fork (x64-emulated on Windows ARM64). Written to
  # a file and unpacked in a second command, so a failing pack is never masked.
  tar -cf "$LIST.tar" -T "$LIST"
  tar -xf "$LIST.tar" -C "$DST"
  rm -f "$LIST.tar"
fi
rm -f "$LIST"
