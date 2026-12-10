#!/bin/sh
# The standard library's C glue compiles without a warning (-Wall -Wextra
# -Werror) at the level `pionc build --release` uses (-Os, with glibc's
# -D_FORTIFY_SOURCE=2 checks, which need optimization) and at -O0 (debug
# builds). Linux / POSIX sources: std/*/csrc/*.c except the Windows, macOS
# and Android ones (scripts/test-windows.sh checks *_win.c for the MSVC ABI).
# Each file gets the -I entries of its package's pion.toml cc_flags and the
# runtime headers, as pionc compiles it. Compile only.
# usage: sh scripts/check-std-csrc-warnings.sh [cc]
set -eu
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
CC_BIN="${1:-${CC:-cc}}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
[ "$(uname -s)" = Linux ] || { echo "[SKIP] std C glue warning check: Linux sources (this is $(uname -s))"; exit 0; }
T0=$(date +%s)
JOBS="$(nproc 2>/dev/null || echo 4)"
N=0
for src in "$ROOT_DIR"/std/*/csrc/*.c; do
  case "$src" in *_win.c | *_macos.c | *_android.c) continue ;; esac
  pkg="${src%/csrc/*}"
  inc=""
  for f in $(grep -o '"-I[^"]*"' "$pkg/pion.toml" 2>/dev/null | tr -d '"'); do
    d="${f#-I}"
    case "$d" in /*) ;; *) d="$pkg/$d" ;; esac
    inc="$inc -I$d"
  done
  for lvl in "-Os -D_FORTIFY_SOURCE=2" "-O0"; do
    N=$((N + 1))
    # In parallel, at most $JOBS at a time (the CI policy step is on the
    # critical path of the Linux bootstrap job).
    if [ $((N % JOBS)) = 0 ]; then wait; fi
    # shellcheck disable=SC2086
    ( "$CC_BIN" $lvl -Wall -Wextra -Werror $inc -I"$ROOT_DIR/runtime" -c "$src" -o "$TMP/$N.o" 2>"$TMP/$N.err" ||
      { echo "FAIL: ${src#"$ROOT_DIR"/} ($lvl):"; cat "$TMP/$N.err"; } > "$TMP/$N.fail" ) &
  done
done
wait
[ "$N" -gt 0 ] || { echo "FAIL: no std/*/csrc/*.c found" >&2; exit 1; }
FAILS=0
for f in "$TMP"/*.fail; do
  [ -f "$f" ] || continue
  cat "$f" >&2
  FAILS=$((FAILS + 1))
done
[ "$FAILS" = 0 ] || { echo "FAIL: $FAILS std C glue compile(s) with warnings" >&2; exit 1; }
echo "[PASS] std/*/csrc/*.c -Wall -Wextra -Werror at -Os -D_FORTIFY_SOURCE=2 and -O0: $N compiles with $("$CC_BIN" --version | head -1) in $(( $(date +%s) - T0 ))s"
