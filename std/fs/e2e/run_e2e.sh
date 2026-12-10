#!/bin/sh
set -eu

# std/fs cross-process E2E (Linux, macOS, Windows MSYS2): `rm -rf`, `cp -r`
# and `find` written with std/fs over a fixture with Unicode names, an empty
# file, a read-only file and (POSIX) symlinks pointing out of the tree and
# into a loop; a streaming hash of a multi-chunk file; and file locks raced
# between processes (holder / waiter / killed holder / shared holders).
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'chmod -R u+w "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT

APP="$TMP_DIR/fs_e2e.exe"
"$PIONC" build -o "$APP" "$ROOT_DIR/std/fs/e2e/app"

fail() {
  echo "FAIL: std/fs e2e: $1" >&2
  exit 1
}

expect_eq() {
  if [ "$2" != "$3" ]; then
    printf 'FAIL: std/fs e2e: %s\n--- got:\n%s\n--- want:\n%s\n' "$1" "$2" "$3" >&2
    exit 1
  fi
}

IS_WIN=0
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) IS_WIN=1 ;;
esac

W="$TMP_DIR/w"
mkdir "$W"
FIXTURE=$("$APP" mkfixture "$W" | tr -d '\r')
LINKS=1
case "$FIXTURE" in
  "fixture ok") ;;
  "fixture ok (no symlinks:"*)
    # Only Windows without Developer Mode / symlink privilege gets here.
    [ "$IS_WIN" = 1 ] || fail "mkfixture: $FIXTURE"
    LINKS=0
    echo "std/fs e2e: $FIXTURE -> running without symlink fixtures"
    ;;
  *) fail "mkfixture: $FIXTURE" ;;
esac
SUB='数据 ✓'

if [ "$LINKS" = 0 ]; then
  FIND_PLAIN=$(printf 'd .\nf ./a.txt\nf ./empty\nf ./ro.txt\nd ./%s\nf ./%s/b.txt\nd ./%s/deep\nf ./%s/deep/c.txt' "$SUB" "$SUB" "$SUB" "$SUB")
  FIND_FOLLOW="$FIND_PLAIN"
else
  FIND_PLAIN=$(printf 'd .\nf ./a.txt\nf ./empty\nf ./ro.txt\nd ./%s\nf ./%s/b.txt\nd ./%s/deep\nf ./%s/deep/c.txt\nl ./%s/deep/up\nl ./%s/to-outside' "$SUB" "$SUB" "$SUB" "$SUB" "$SUB" "$SUB")
  # -L: `deep/up` (-> ..) is a loop back to an ancestor: listed, not entered;
  # `to-outside` is entered.
  FIND_FOLLOW=$(printf 'd .\nf ./a.txt\nf ./empty\nf ./ro.txt\nd ./%s\nf ./%s/b.txt\nd ./%s/deep\nf ./%s/deep/c.txt\nd ./%s/deep/up\nd ./%s/to-outside\nf ./%s/to-outside/keep.txt' "$SUB" "$SUB" "$SUB" "$SUB" "$SUB" "$SUB" "$SUB")
fi

# 1. find: sorted pre-order, links not followed by default, -L loop-safe,
#    -maxdepth and pruning a subtree.
expect_eq "find" "$("$APP" find "$W/tree" | tr -d '\r')" "$FIND_PLAIN"
expect_eq "find -L" "$("$APP" find -L "$W/tree" | tr -d '\r')" "$FIND_FOLLOW"
expect_eq "find -maxdepth 1" "$("$APP" find -maxdepth 1 "$W/tree" | tr -d '\r')" "$(printf 'd .\nf ./a.txt\nf ./empty\nf ./ro.txt\nd ./%s' "$SUB")"
expect_eq "find -prune" "$("$APP" find -prune "$SUB" "$W/tree" | tr -d '\r')" "$(printf 'd .\nf ./a.txt\nf ./empty\nf ./ro.txt\nd ./%s' "$SUB")"

# 2. cp -r: same tree, same bytes, read-only bit and link targets kept,
#    nothing outside duplicated.
"$APP" cpr "$W/tree" "$W/copy"
expect_eq "cp -r tree" "$("$APP" find "$W/copy" | tr -d '\r')" "$FIND_PLAIN"
for F in a.txt empty ro.txt "$SUB/b.txt" "$SUB/deep/c.txt"; do
  cmp "$W/tree/$F" "$W/copy/$F" || fail "cp -r content of $F"
done
[ -w "$W/copy/ro.txt" ] && [ "$(id -u 2>/dev/null || echo 1)" != 0 ] && fail "cp -r lost the read-only bit"
if [ "$LINKS" = 1 ] && [ "$IS_WIN" = 0 ]; then
  [ "$(readlink "$W/copy/$SUB/to-outside")" = "$W/outside" ] || fail "cp -r link target"
  [ "$(readlink "$W/copy/$SUB/deep/up")" = ".." ] || fail "cp -r relative link target"
fi

# 3. rm -rf: both trees gone (read-only file, links out and loop included),
#    the outside directory untouched, a missing path is fine.
"$APP" rmrf "$W/copy" "$W/tree" "$W/never-existed"
[ ! -e "$W/tree" ] && [ ! -e "$W/copy" ] || fail "rm -rf left the tree"
[ "$(cat "$W/outside/keep.txt")" = "keep" ] || fail "rm -rf touched the outside"
[ "$(ls "$W/outside")" = "keep.txt" ] || fail "rm -rf changed the outside listing"

# 4. Streaming hash of a ~2.4 MB file (38 chunks): FNV-1a 64 equals Python's.
python3 - "$W/big.bin" > "$W/hash.want" <<'PY'
import sys
data = bytes((i * 131 + (i >> 9)) & 0xFF for i in range(2500003))
open(sys.argv[1], "wb").write(data)
h = 0xcbf29ce484222325
for b in data:
    h = ((h ^ b) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
print(len(data), h)
PY
expect_eq "streaming hash" "$("$APP" hash "$W/big.bin" | tr -d '\r')" "$(tr -d '\r' < "$W/hash.want")"

# 5. Locks across processes (no sleeps: every step waits on a child's line).
expect_eq "locks" "$("$APP" drive "$W" | tr -d '\r')" "fs_e2e locks ok"

# 6. Caller-side IoError: a missing config gives the defaults, a present one is
#    read, any other failure (here: a directory) is reported by kind; `?` on
#    fs:: calls inside a Result[_, String] function reports the message.
expect_eq "config missing" "$("$APP" config "$W/no-such.conf" | tr -d '\r')" "config: <defaults>"
printf 'port=8080\nx\n' > "$W/app.conf"
expect_eq "config present" "$("$APP" config "$W/app.conf" | tr -d '\r')" "config: port=8080"
set +e
"$APP" config "$W" > "$W/cfg.out"; RC=$?
set -e
OUT=$(tr -d '\r' < "$W/cfg.out")
expect_eq "config is a directory" "$OUT (rc=$RC)" "config error: is_a_directory (rc=2)"
printf 'hello\nWorld 42\n' > "$W/in.txt"
expect_eq "upcase" "$("$APP" upcase "$W/in.txt" "$W/out.txt" | tr -d '\r')" "upcase ok"
expect_eq "upcase content" "$(tr -d '\r' < "$W/out.txt")" "$(printf 'HELLO\nWORLD 42')"
set +e
"$APP" upcase "$W/missing.txt" "$W/out2.txt" > "$W/up.out"; RC=$?
set -e
OUT=$(tr -d '\r' < "$W/up.out")
case "$OUT" in
  "upcase error: "*"missing.txt") ;;
  *) fail "upcase missing source: $OUT" ;;
esac
[ "$RC" = 3 ] || fail "upcase missing source exit code $RC"
[ ! -e "$W/out2.txt" ] || fail "upcase created the output before failing on the input"

echo "[PASS] std/fs e2e (find / find -L loop-safe / -maxdepth / prune, cp -r incl. read-only + links, rm -rf without leaving the tree, streaming hash, cross-process locks incl. killed holder, IoError kinds + ? in Result[_, String] callers)"
