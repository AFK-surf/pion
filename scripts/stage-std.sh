#!/bin/sh
# Stage only the sources needed by { std = true } dependencies.
#   sh scripts/stage-std.sh <src_std_dir> <dst_dir>   (dst: <prefix>/share/pion/std)
set -eu
export LC_ALL=C

[ $# -eq 2 ] || { echo "usage: sh scripts/stage-std.sh <src_std_dir> <dst_dir>" >&2; exit 2; }
SRC="$1"
DST="$2"
[ -d "$SRC" ] || { echo "FAIL: standard library directory not found: $SRC" >&2; exit 1; }

rm -rf "$DST"
mkdir -p "$DST"
DST="$(CDPATH='' cd -- "$DST" && pwd -P)"
LIST="$DST/.stage-std.list"
trap 'rm -f "$LIST" "$LIST.sorted" "$LIST.tar" "$LIST.err"' EXIT
CDPATH='' cd -- "$SRC"
set --
for PKG_DIR in ./*/; do
  [ -f "${PKG_DIR}pion.toml" ] || continue
  set -- "$@" "${PKG_DIR%/}"
done
[ "$#" -gt 0 ] || { echo "FAIL: no standard library packages in $SRC" >&2; exit 1; }

# Validate paths before line-based sorting (no GNU sort -z dependency).
# -exec ... + batches the shell invocations and propagates a failed batch.
find -H "$@" \( -name '.*' -o -name e2e \) -prune -o -type f -exec sh -ec '
  for path do
    rel=${path#./*/}
    case "${path##*/}" in *_test_*|*_test.*) continue ;; esac
    case "$rel" in
      pion.toml|src/*.pion|csrc/*.c|csrc/*.h|csrc/*.cc|csrc/*.cpp|csrc/*.hpp|csrc/*.hh|csrc/*.hxx|csrc/*.inc|csrc/*.m|csrc/*.mm|csrc/*.S) ;;
      csrc/*.o|csrc/*.orig|csrc/*~) continue ;;
      csrc/*) echo "FAIL: unknown standard library csrc extension: $path" >&2; exit 1 ;;
      */*) continue ;;
      *.pion) ;;
      *) continue ;;
    esac
    case "$path" in
      *[[:cntrl:]]*) echo "FAIL: control character in standard library path" >&2; exit 1 ;;
    esac
    printf "%s\n" "$path"
  done
' sh {} + > "$LIST"
sort "$LIST" > "$LIST.sorted"
# NUL records keep whitespace and backslashes literal for both readers.
tr '\n' '\000' < "$LIST.sorted" > "$LIST"
if [ "$(uname -s)" = Darwin ]; then
  # BSD cpio can report a skipped file on stderr and still exit zero.
  if ! /usr/bin/cpio -0pd --quiet "$DST" < "$LIST" 2> "$LIST.err" || [ -s "$LIST.err" ]; then
    cat "$LIST.err" >&2
    exit 1
  fi
else
  # Avoid spawning mkdir and cp per file (especially costly on MSYS2).
  tar -cf "$LIST.tar" --null -T "$LIST"
  tar -xf "$LIST.tar" -C "$DST"
fi
