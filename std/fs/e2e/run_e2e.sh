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
SHM_DIR=""
trap 'chmod -R u+w "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"; [ -z "$SHM_DIR" ] || rm -rf "$SHM_DIR"' EXIT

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

# 7. copy_all (Go os.CopyFS / cp -pPR) over a fresh fixture: the same tree as
#    cp -r, bytes, read-only bit and link targets kept, nothing from outside
#    copied; copying again collides (AlreadyExists, nothing overwritten) and a
#    destination inside the source is refused.
W2="$TMP_DIR/w2"
mkdir "$W2"
"$APP" mkfixture "$W2" > /dev/null
expect_eq "copy_all" "$("$APP" cpa "$W2/tree" "$W2/copy" | tr -d '\r')" "cpa ok"
expect_eq "copy_all tree" "$("$APP" find "$W2/copy" | tr -d '\r')" "$FIND_PLAIN"
for F in a.txt empty ro.txt "$SUB/b.txt" "$SUB/deep/c.txt"; do
  cmp "$W2/tree/$F" "$W2/copy/$F" || fail "copy_all content of $F"
done
[ -w "$W2/copy/ro.txt" ] && [ "$(id -u 2>/dev/null || echo 1)" != 0 ] && fail "copy_all lost the read-only bit"
if [ "$LINKS" = 1 ] && [ "$IS_WIN" = 0 ]; then
  [ "$(readlink "$W2/copy/$SUB/to-outside")" = "$W2/outside" ] || fail "copy_all link target"
  [ "$(readlink "$W2/copy/$SUB/deep/up")" = ".." ] || fail "copy_all relative link target"
fi
[ "$(ls "$W2/outside")" = "keep.txt" ] || fail "copy_all changed the outside"
set +e
"$APP" cpa "$W2/tree" "$W2/copy" > "$W2/cpa.out"; RC=$?
set -e
OUT=$(tr -d '\r' < "$W2/cpa.out")
expect_eq "copy_all again" "$OUT (rc=$RC)" "cpa error: already_exists (rc=5)"
set +e
"$APP" cpa "$W2/tree" "$W2/tree/$SUB/inner" > "$W2/cpa.out"; RC=$?
set -e
OUT=$(tr -d '\r' < "$W2/cpa.out")
expect_eq "copy_all into itself" "$OUT (rc=$RC)" "cpa error: invalid_input (rc=5)"
[ ! -e "$W2/tree/$SUB/inner" ] || fail "copy_all into itself created something"

# 8. mv with fs::move_path: one rename on the same filesystem; across
#    filesystems (Linux: /dev/shm when it is another filesystem) rename says
#    CrossesDevices and move_path copies beside the target, renames the copy
#    into place, then removes the source (file and tree, links and read-only
#    bit kept).
mkdir "$W2/inbox"
printf 'move me' > "$W2/m1.txt"
expect_eq "mv same fs" "$("$APP" mv "$W2/m1.txt" "$W2/inbox" | tr -d '\r')" "mv: renamed"
[ ! -e "$W2/m1.txt" ] && [ "$(cat "$W2/inbox/m1.txt")" = "move me" ] || fail "mv same fs result"
XDEV=0
if [ "$IS_WIN" = 0 ] && [ -d /dev/shm ] && [ -w /dev/shm ]; then
  if [ "$(stat -c %d /dev/shm 2>/dev/null)" != "$(stat -c %d "$TMP_DIR" 2>/dev/null)" ]; then
    SHM_DIR=$(mktemp -d /dev/shm/pion-fs-e2e.XXXXXX)
    XDEV=1
  fi
fi
if [ "$XDEV" = 1 ]; then
  expect_eq "mv file across devices" "$("$APP" mv "$W2/inbox/m1.txt" "$SHM_DIR" | tr -d '\r')" "mv: copied across devices"
  [ ! -e "$W2/inbox/m1.txt" ] && [ "$(cat "$SHM_DIR/m1.txt")" = "move me" ] || fail "mv file across devices result"
  expect_eq "mv tree across devices" "$("$APP" mv "$W2/copy" "$SHM_DIR" | tr -d '\r')" "mv: copied across devices"
  [ ! -e "$W2/copy" ] || fail "mv tree across devices left the source"
  expect_eq "mv tree across devices: tree" "$("$APP" find "$SHM_DIR/copy" | tr -d '\r')" "$FIND_PLAIN"
  [ "$(readlink "$SHM_DIR/copy/$SUB/to-outside")" = "$W2/outside" ] || fail "mv across devices: link target"
  [ -w "$SHM_DIR/copy/ro.txt" ] && [ "$(id -u)" != 0 ] && fail "mv across devices lost the read-only bit"
  echo "std/fs e2e: mv across devices RAN ($TMP_DIR -> /dev/shm)"
else
  echo "std/fs e2e: mv across devices SKIPPED (no /dev/shm on another filesystem than $TMP_DIR)"
fi

# 9. create_dir_all raced by two processes over the same 30x30 tree: both
#    succeed (a directory the other created in between counts as created).
"$APP" mkdirp-race "$W2/race" 30 > "$W2/race1.out" &
P1=$!
"$APP" mkdirp-race "$W2/race" 30 > "$W2/race2.out" &
P2=$!
wait "$P1" || fail "mkdirp-race 1 exited non-zero"
wait "$P2" || fail "mkdirp-race 2 exited non-zero"
expect_eq "mkdirp race" "$(tr -d '\r' < "$W2/race1.out") $(tr -d '\r' < "$W2/race2.out")" "mkdirp ok mkdirp ok"
[ -d "$W2/race/29/29" ] || fail "mkdirp race tree"

# 10. write_atomic: two writers replacing one file 20 times each while a
#     reader reads it 40 times: every read is exactly one writer's content,
#     and no temporary file is left. Timing-dependent (Windows sharing modes
#     during a rename), so it repeats PION_FS_E2E_STRESS rounds on a pull
#     request whose branch name contains "std-fs" (8 on Windows, 2 on POSIX,
#     where F_FULLFSYNC makes a round take ~2 s), 1 elsewhere.
STRESS="${PION_FS_E2E_STRESS:-}"
if [ -z "$STRESS" ]; then
  case "${GITHUB_HEAD_REF:-}" in
    *std-fs*) if [ "$IS_WIN" = 1 ]; then STRESS=8; else STRESS=2; fi ;;
    *) STRESS=1 ;;
  esac
fi
mkdir "$W2/atomic"
"$APP" atomic-write "$W2/atomic/state" 0 1 > /dev/null
ROUND=0
while [ "$ROUND" -lt "$STRESS" ]; do
  "$APP" atomic-write "$W2/atomic/state" 1 20 > "$W2/aw1.out" &
  P1=$!
  "$APP" atomic-write "$W2/atomic/state" 2 20 > "$W2/aw2.out" &
  P2=$!
  "$APP" atomic-read "$W2/atomic/state" 40 > "$W2/ar.out" || fail "atomic reader saw a torn or mixed file (round $ROUND)"
  wait "$P1" || fail "atomic writer 1 (round $ROUND)"
  wait "$P2" || fail "atomic writer 2 (round $ROUND)"
  expect_eq "write_atomic race (round $ROUND)" "$(tr -d '\r' < "$W2/aw1.out") $(tr -d '\r' < "$W2/aw2.out") $(tr -d '\r' < "$W2/ar.out")" "writer 1 ok writer 2 ok reader ok 40"
  expect_eq "write_atomic leaves no temporary (round $ROUND)" "$(ls -A "$W2/atomic")" "state"
  ROUND=$((ROUND + 1))
done
echo "std/fs e2e: write_atomic race: $STRESS round(s)"

if [ "$IS_WIN" = 0 ]; then
  # 11. A write that fails midway (RLIMIT_FSIZE: the 200 KB write passes the
  #     limit, SIGXFSZ ignored so write(2) says EFBIG) leaves no temporary and
  #     no target.
  mkdir "$W2/lim"
  OUT=$( (ulimit -f 16 && trap '' XFSZ && exec "$APP" atomic-one "$W2/lim/f" 200000) | tr -d '\r')
  expect_eq "write_atomic past the file-size limit" "$OUT" "atomic error: file_too_large"
  expect_eq "write_atomic failure leaves nothing" "$(ls -A "$W2/lim")" ""
  # 12. read_file of a FIFO reads until the writer closes it.
  mkfifo "$W2/fifo"
  "$APP" readfile "$W2/fifo" > "$W2/fifo.out" &
  P1=$!
  printf 'through a fifo' > "$W2/fifo"
  wait "$P1" || fail "readfile fifo"
  expect_eq "read_file fifo" "$(tr -d '\r' < "$W2/fifo.out")" "readfile 14 through a fifo"
  # 13. A tree deeper than the descriptor limit allows (each level holds two
  #     descriptors in copy_all, one in remove_all): RLIMIT_NOFILE lowered to
  #     64 in a child, 100 levels. Both fail with Other (code EMFILE, 24 on
  #     Linux and macOS) — no panic, no descriptor left open (40 files open
  #     after it), and what copy_all already copied stays, its unfinished
  #     directories at 0o700.
  "$APP" mkdeep "$W2/deep" 100 > /dev/null
  OUT=$( (ulimit -n 64 && exec "$APP" fdlimit cpa "$W2/deep" "$W2/deep-copy") | tr -d '\r')
  expect_eq "copy_all past RLIMIT_NOFILE" "$OUT" "cpa: other code=24; 40 files opened after it"
  [ -d "$W2/deep-copy/d/d/d" ] || fail "copy_all past RLIMIT_NOFILE: the copied part is missing"
  [ "$(ls -ld "$W2/deep-copy/d" | cut -c1-10)" = "drwx------" ] || fail "copy_all past RLIMIT_NOFILE: unfinished directory not 0700"
  OUT=$( (ulimit -n 64 && exec "$APP" fdlimit rma "$W2/deep") | tr -d '\r')
  expect_eq "remove_all past RLIMIT_NOFILE" "$OUT" "rma: other code=24; 40 files opened after it"
else
  echo "std/fs e2e: write_atomic file-size limit, read_file FIFO and descriptor-limit checks SKIPPED (Windows: no RLIMIT_FSIZE, no FIFOs, no RLIMIT_NOFILE)"
fi

echo "[PASS] std/fs e2e (find / find -L loop-safe / -maxdepth / prune, cp -r incl. read-only + links, rm -rf without leaving the tree, streaming hash, cross-process locks incl. killed holder, IoError kinds + ? in Result[_, String] callers, copy_all, mv via move_path (rename / copy + remove across devices), create_dir_all and write_atomic raced between processes, write_atomic past RLIMIT_FSIZE, read_file of a FIFO)"
