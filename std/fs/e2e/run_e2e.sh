#!/bin/sh
set -eu

# std/fs cross-process E2E (Linux, macOS, Windows MSYS2). Steps 1-6 live in
# std/fs/e2e/app/main_test.pion as `test "..." (w : World)` blocks that drive
# the package's own executable (`[test] build_bin = true`) through std/cmdtest;
# steps 7-17 are driven below.
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
# Steps 1-6 (find, cp -r, rm -rf, hash, locks, IoError callers) are
# `test "..." (w : World)` blocks in std/fs/e2e/app/main_test.pion.
TESTS=$("$PIONC" test "$ROOT_DIR/std/fs/e2e/app" 2>&1) || {
  printf '%s\n' "$TESTS"
  exit 1
}
printf '%s\n' "$TESTS"
# A passing suite shows only its [SUMMARY] lines in the CI log.
printf '%s\n' "$TESTS" | tr -d '\r' | sed -n '/^test .*mapping.* ok$/s/^/[SUMMARY] /p; /still mapped/s/^/[SUMMARY] /p'

# Steps 7-13 (#591) stay in shell for now: process races, ulimit, FIFOs and
# a second filesystem; step 14 needs a named pipe server (Python on Windows).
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

# Native allocation profiling is supported on Linux and macOS.
if [ "$IS_WIN" = 0 ]; then
  env -u PION_RT_LIB "$PIONC" bench --filter read_line --profile=alloc --sample-rate 1 --iters 1 --samples 1 --json \
    "$ROOT_DIR/std/fs/e2e/app" > "$TMP_DIR/lines.json"
  python3 -S - "$TMP_DIR/lines.json" <<'PYTHON'
import json, sys
with open(sys.argv[1]) as f:
    m = json.load(f)["managed"]
# File (with its AtomicInt and Mutex) + Ok, LineReader + Bytes and EOF Ok (close's `Ok(())` is static). Each non-empty text line
# adds its String, Line::Text and Ok (no intermediate BytesView); the empty
# line `""` in `"alpha\nbeta\r\n\ntail"` reuses the immortal empty singleton
# (only Line::Text and Ok).
assert m["alloc_count"] == 7 + 3 * 3 + 2 and m["inuse_count"] == 0, m
PYTHON
  env -u PION_RT_LIB "$PIONC" bench --filter missing_path --profile=alloc --sample-rate 1 --iters 1 --samples 1 --json \
    "$ROOT_DIR/std/fs/e2e/app" > "$TMP_DIR/missing.json"
  python3 -S - "$TMP_DIR/missing.json" <<'PYTHON'
import json, sys
with open(sys.argv[1]) as f:
    m = json.load(f)["managed"]
# One `Ok(None)` box each from try_stat and try_lstat; try_exists returns a
# static `Ok(false)`. No error, message or Metadata.
assert m["alloc_count"] == 2 and m["inuse_count"] == 0, m
PYTHON
fi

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

# Inspect the opened handle. Junctions do not require symlink privilege.
expect_eq "nofollow file" "$("$APP" nofollow "$W/tree/a.txt" | tr -d '\r')" "f"
expect_eq "nofollow directory" "$("$APP" nofollow "$W/tree" | tr -d '\r')" "d"
if [ "$LINKS" = 1 ]; then
  expect_eq "nofollow symlink" "$("$APP" nofollow "$W/tree/$SUB/to-outside" | tr -d '\r')" "filesystem_loop"
fi
if [ "$IS_WIN" = 1 ]; then
  if command -v cygpath >/dev/null 2>&1; then
    JUNC_W=$(cygpath -w "$W/junction")
    TREE_W=$(cygpath -w "$W/tree")
  else
    JUNC_W=$(python3 -S -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$W/junction")
    TREE_W=$(python3 -S -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$W/tree")
  fi
  MSYS_NO_PATHCONV=1 cmd.exe /c mklink /J "$JUNC_W" "$TREE_W" >/dev/null
  OUT=$("$APP" nofollow "$W/junction" | tr -d '\r')
  # Pass the trailing backslash verbatim, without MSYS argument conversion.
  TRAILING=$(MSYS_NO_PATHCONV=1 "$APP" nofollow "$JUNC_W\\" | tr -d '\r')
  MSYS_NO_PATHCONV=1 cmd.exe /c rmdir "$JUNC_W" >/dev/null
  expect_eq "nofollow junction" "$OUT" "filesystem_loop"
  expect_eq "nofollow junction with trailing separator" "$TRAILING" "filesystem_loop"
fi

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
  "$APP" atomic-read "$W2/atomic/state" 40 > "$W2/ar.out" || fail "atomic reader failed (round $ROUND)"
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
  # No writer: a blocking open would hang. Bound the regression on macOS too.
  python3 -S - "$APP" "$W2/fifo" <<'PYTHON'
import subprocess, sys
out = subprocess.check_output([sys.argv[1], "nofollow", sys.argv[2]], timeout=10)
if out != b"o\n":
    sys.exit(f"expected FIFO metadata Other, got {out!r}")
PYTHON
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

# 14. The named-pipe client of docs/cli-guide.md (fs::open + write_all +
#     sync, retrying on ResourceBusy) against a real named pipe server
#     (pipe_server.py, ctypes CreateNamedPipeW): a free pipe gets the line
#     byte for byte and can only identify the client (SQOS), a missing pipe is
#     NotFound, a busy single-instance pipe is ResourceBusy (ERROR_PIPE_BUSY)
#     until it is free; the verbatim spelling `\\?\pipe\` and (when this
#     machine reaches itself over SMB, else SKIPPED) `\\localhost\pipe\`
#     are pipes too.
if [ "$IS_WIN" = 1 ]; then
  T0=$(date +%s)
  APP_W=$APP
  if command -v cygpath >/dev/null 2>&1; then
    APP_W=$(cygpath -w "$APP")
  fi
  python3 -S "$ROOT_DIR/std/fs/e2e/pipe_server.py" "$APP_W" || fail "named pipe client (details above)"
  echo "std/fs e2e: named pipe client: $(( $(date +%s) - T0 ))s"
else
  echo "std/fs e2e: named pipe client SKIPPED (Windows only)"
fi

# 15. SQLite in another process uses the same pending and reserved bytes.
PYTHON=$(python3 -S -c 'import sys; sys.stdout.write(sys.executable)')
"$APP" drive-sqlite-lock "$TMP_DIR/locks.db" "$PYTHON" "$ROOT_DIR/std/fs/e2e/sqlite_lock.py"

# 16. Shared mappings: two processes, Pion with Pion and Pion with C, hand
#     blocks to each other and race a double-written header (SQLite's
#     walIndexWriteHdr / walIndexTryHdr); misuse ends the process.
PION_FS_E2E_APP="$APP" sh "$ROOT_DIR/std/fs/e2e/map_stress.sh" "$PIONC"

# 16b. Misuse cases run concurrently (each with its own backing file) in a single
#      Python pool so Windows avoids 18 serial MSYS2 subshell forks.
APP_MISUSE="$APP"
TMP_MISUSE="$TMP_DIR"
if [ "$IS_WIN" = 1 ] && command -v cygpath >/dev/null 2>&1; then
  APP_MISUSE=$(cygpath -w "$APP")
  TMP_MISUSE=$(cygpath -w "$TMP_DIR")
fi
python3 -S - "$APP_MISUSE" "$TMP_MISUSE" <<'PY' || fail "map-misuse checks"
import concurrent.futures as cf, os, subprocess, sys
try:
    import resource
    def _no_core():
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
except Exception:
    _no_core = None

app, tmp = sys.argv[1], sys.argv[2]
outside = "is outside the SharedMap of 4096 bytes or not aligned to"
voutside = "is outside the MapView of 4096 bytes or not aligned to"
cases = [
    ("past-end", f"4 bytes at 4096 {outside} 4"),
    ("before-start", f"4 bytes at -4 {outside} 4"),
    ("store-past-end", f"2 bytes at 4096 {outside} 2"),
    ("unaligned-u32", f"4 bytes at 2 {outside} 4"),
    ("unaligned-u16", f"2 bytes at 1 {outside} 2"),
    ("u16-value", "map_store_u16 of 65536"),
    ("copy-past-end", f"8 bytes at 4089 {outside} 1"),
    ("copy-overflow", f"8 bytes at 2147483647 {outside} 1"),
    ("copy-past-buffer", "copy of 8 bytes at 1 of a buffer of 8 bytes"),
    ("copy-negative", "copy of -1 bytes"),
    ("read-only-buffer", "cannot mutate read-only mmap Bytes"),
    ("after-unmap", "4 bytes at 0 of a SharedMap of 4096 bytes after unmap"),
    ("copy-after-unmap", "0 bytes at 0 of a SharedMap of 4096 bytes after unmap"),
    ("share-after-unmap", "0 bytes at 0 of a SharedMap of 4096 bytes after unmap"),
    ("shared-past-end", f"4 bytes at 4096 {outside} 4"),
    ("shared-after-unmap", "4 bytes at 8 of a SharedMap of 4096 bytes after unmap"),
    ("anonymous-past-end", f"4 bytes at 4096 {outside} 4"),
    ("anonymous-after-unmap", "4 bytes at 0 of a SharedMap of 4096 bytes after unmap"),
    ("view-past-end", f"4 bytes at 4096 {voutside} 4"),
    ("view-before-start", f"4 bytes at -4 {voutside} 4"),
    ("view-store-past-end", f"2 bytes at 4096 {voutside} 2"),
    ("view-unaligned-u32", f"4 bytes at 2 {voutside} 4"),
    ("view-unaligned-u16", f"2 bytes at 1 {voutside} 2"),
    ("view-u16-value", "MapView::store_u16 of 65536"),
    ("view-copy-past-end", f"8 bytes at 4089 {voutside} 1"),
    ("view-copy-overflow", f"8 bytes at 2147483647 {voutside} 1"),
    ("view-copy-past-buffer", "copy of 8 bytes at 1 of a buffer of 8 bytes"),
    ("view-copy-negative", "copy of -1 bytes"),
    ("view-read-only-buffer", "cannot mutate read-only mmap Bytes"),
    ("view-after-unpin", "4 bytes at 0 of a MapView of 4096 bytes after unpin"),
    ("view-after-unpin-u16", "2 bytes at 0 of a MapView of 4096 bytes after unpin"),
    ("view-zero-read-after-unpin", "0 bytes at 0 of a MapView of 4096 bytes after unpin"),
    ("view-zero-write-after-unpin", "0 bytes at 0 of a MapView of 4096 bytes after unpin"),
    ("view-escape-with-map", "4 bytes at 0 of a MapView of 4096 bytes after unpin"),
    ("view-escape-with-map-zero-write", "0 bytes at 0 of a MapView of 4096 bytes after unpin"),
    ("pin-after-unmap", "0 bytes at 0 of a SharedMap of 4096 bytes after unmap"),
]

def check_one(item):
    idx, (name, want) = item
    path = os.path.join(tmp, f"misuse_{idx}")
    kw = {"preexec_fn": _no_core} if _no_core is not None and os.name != "nt" else {}
    r = subprocess.run([app, "map-misuse", name, path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kw)
    out = r.stdout.decode("utf-8", "replace")
    if r.returncode == 0:
        return f"map-misuse {name}: exited 0: {out}"
    if want not in out:
        return f"map-misuse {name}: exit {r.returncode}: {out}"
    return None

workers = min(4, os.cpu_count() or 1)
with cf.ThreadPoolExecutor(max_workers=workers) as pool:
    errs = [e for e in pool.map(check_one, enumerate(cases)) if e]
if errs:
    sys.stderr.write("\n".join(errs) + "\n")
    sys.exit(1)
PY
echo "[SUMMARY] std/fs shared mapping: 36 misuses refused"

# 16c. Compile-time negative checks: MapView is !Send (cannot be captured by
#      spawn or sent through a Channel).
NEG_ROOT="$ROOT_DIR"
if [ "$IS_WIN" = 1 ] && command -v cygpath >/dev/null 2>&1; then
  NEG_ROOT=$(cygpath -m "$ROOT_DIR")
fi
for NEG in spawn chan; do
  NEG_DIR="$TMP_DIR/neg_view_$NEG"
  NEG_DIR_ARG="$NEG_DIR"
  if [ "$IS_WIN" = 1 ] && command -v cygpath >/dev/null 2>&1; then
    NEG_DIR_ARG=$(cygpath -m "$NEG_DIR")
  fi
  mkdir -p "$NEG_DIR/src"
  printf '[package]\nname = "neg_view_%s"\nversion = "0.1.0"\n\n[dependencies]\nfs = { path = "%s/std/fs" }\n' "$NEG" "$NEG_ROOT" > "$NEG_DIR/pion.toml"
  if [ "$NEG" = spawn ]; then
    cat > "$NEG_DIR/src/main.pion" <<'PION'
import "fs"

pub fn main(w : World) -> Int {
  let m = match fs::map_anonymous(w, 4096) {
    Ok(m) => m
    Err(e) => panic(e.message)
  }
  let v = fs::pin_map(w, m)
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = v.load_u32(0)
    })
  })
  let _ = fs::unpin_map(w, v)
  let _ = fs::unmap(w, m)
  0
}
PION
  else
    cat > "$NEG_DIR/src/main.pion" <<'PION'
import "fs"

pub fn main(w : World) -> Int {
  let m = match fs::map_anonymous(w, 4096) {
    Ok(m) => m
    Err(e) => panic(e.message)
  }
  let v = fs::pin_map(w, m)
  let ch : Channel[fs::MapView] = Channel::new(1)
  let _ = ch.send(v)
  let _ = fs::unpin_map(w, v)
  let _ = fs::unmap(w, m)
  0
}
PION
  fi
  NEG_OUT=$("$PIONC" check --json "$NEG_DIR_ARG" 2>&1) && fail "MapView !Send check ($NEG) unexpectedly succeeded: $NEG_OUT"
  case "$NEG_OUT" in
    *"E_NOT_SEND"*) ;;
    *) fail "MapView !Send check ($NEG) failed without E_NOT_SEND diagnostic: $NEG_OUT" ;;
  esac
done
echo "[SUMMARY] std/fs shared mapping: MapView !Send compile-time checks refused (spawn, channel)"

# 16d. Compile-time negative checks: MapView and SharedMap fields are private
#      (cannot be mutated, constructed, or updated from outside std/fs).
for NEG in mutate_len construct_view update_map; do
  NEG_DIR="$TMP_DIR/neg_priv_$NEG"
  NEG_DIR_ARG="$NEG_DIR"
  if [ "$IS_WIN" = 1 ] && command -v cygpath >/dev/null 2>&1; then
    NEG_DIR_ARG=$(cygpath -m "$NEG_DIR")
  fi
  mkdir -p "$NEG_DIR/src"
  printf '[package]\nname = "neg_priv_%s"\nversion = "0.1.0"\n\n[dependencies]\nfs = { path = "%s/std/fs" }\n' "$NEG" "$NEG_ROOT" > "$NEG_DIR/pion.toml"
  if [ "$NEG" = mutate_len ]; then
    cat > "$NEG_DIR/src/main.pion" <<'PION'
import "fs"

pub fn main(w : World) -> Int {
  let m = match fs::map_anonymous(w, 4096) {
    Ok(m) => m
    Err(e) => panic(e.message)
  }
  let v = fs::pin_map(w, m)
  v.len = 4096
  let _ = fs::unpin_map(w, v)
  let _ = fs::unmap(w, m)
  0
}
PION
  elif [ "$NEG" = construct_view ]; then
    cat > "$NEG_DIR/src/main.pion" <<'PION'
import "fs"

pub fn main(w : World) -> Int {
  let _ = w
  let v = fs::MapView::{ addr: 0L, len: 4, orig_len: 4, ctrl: 0L }
  let _ = v.length()
  0
}
PION
  else
    cat > "$NEG_DIR/src/main.pion" <<'PION'
import "fs"

pub fn main(w : World) -> Int {
  let m = match fs::map_anonymous(w, 4096) {
    Ok(m) => m
    Err(e) => panic(e.message)
  }
  let m2 = fs::SharedMap::{ ..m, len: 1000000 }
  let _ = fs::unmap(w, m2)
  let _ = fs::unmap(w, m)
  0
}
PION
  fi
  NEG_OUT=$("$PIONC" check --json "$NEG_DIR_ARG" 2>&1) && fail "MapView/SharedMap privacy check ($NEG) unexpectedly succeeded: $NEG_OUT"
  case "$NEG_OUT" in
    *"E_PRIVATE_FIELD"*) ;;
    *) fail "MapView/SharedMap privacy check ($NEG) failed without E_PRIVATE_FIELD diagnostic: $NEG_OUT" ;;
  esac
done
echo "[SUMMARY] std/fs shared mapping: MapView/SharedMap E_PRIVATE_FIELD compile-time checks refused (mutate_len, construct_view, update_map)"

# 16e. Cross-package --release inlining, non-forwarding, and multi-threaded spin-wait
#      for MapView::{load_u32, store_u32, load_u16, store_u16}.
XPKG_DIR="$TMP_DIR/map_xpkg"
XPKG_DIR_ARG="$XPKG_DIR"
if [ "$IS_WIN" = 1 ] && command -v cygpath >/dev/null 2>&1; then
  XPKG_DIR_ARG=$(cygpath -m "$XPKG_DIR")
fi
mkdir -p "$XPKG_DIR/src"
printf '[package]\nname = "map_xpkg"\nversion = "0.1.0"\n\n[dependencies]\nfs = { path = "%s/std/fs" }\n' "$NEG_ROOT" > "$XPKG_DIR/pion.toml"
cat > "$XPKG_DIR/src/main.pion" <<'PION'
import "fs"

pub fn same_fn_u32(v : fs::MapView, x : UInt, n : Int) -> UInt {
  let mut i = 0
  let mut r = 0U
  while i < n {
    v.store_u32(0, x)
    r = v.load_u32(0)
    i = i + 1
  }
  r
}

pub fn same_fn_u16(v : fs::MapView, x : Int, n : Int) -> Int {
  let mut i = 0
  let mut r = 0
  while i < n {
    v.store_u16(4, x)
    r = v.load_u16(4)
    i = i + 1
  }
  r
}

pub fn loop_sum_u32(v : fs::MapView, n : Int) -> UInt {
  let mut i = 0
  let mut s = 0U
  while i < n {
    s = s + v.load_u32(i * 4)
    i = i + 1
  }
  s
}

pub fn loop_sum_u16(v : fs::MapView, n : Int) -> Int {
  let mut i = 0
  let mut s = 0
  while i < n {
    s = s + v.load_u16(i * 2)
    i = i + 1
  }
  s
}

pub fn loop_put_u32(v : fs::MapView, n : Int, x : UInt) -> Unit {
  let mut i = 0
  while i < n {
    v.store_u32(i * 4, x)
    i = i + 1
  }
}

pub fn loop_put_u16(v : fs::MapView, n : Int, x : Int) -> Unit {
  let mut i = 0
  while i < n {
    v.store_u16(i * 2, x)
    i = i + 1
  }
}

pub fn main(w : World) -> Int {
  let m = match fs::map_anonymous(w, 4096) {
    Ok(m) => m
    Err(e) => panic(e.message)
  }
  let v = fs::pin_map(w, m)
  if same_fn_u32(v, 0x13579BDFU, 1) != 0x13579BDFU { panic("same_fn_u32 mismatch") }
  if same_fn_u16(v, 0xBEEF, 1) != 0xBEEF { panic("same_fn_u16 mismatch") }
  loop_put_u32(v, 4, 7U)
  if loop_sum_u32(v, 4) != 28U { panic("loop_sum_u32 mismatch") }
  loop_put_u16(v, 4, 9)
  if loop_sum_u16(v, 4) != 36 { panic("loop_sum_u16 mismatch") }
  // Clear handshake slots: [0]=u32 done, [4]=u16 done, [8]=u32 ready, [12]=u16 ready
  v.store_u32(0, 0U)
  v.store_u16(4, 0)
  v.store_u32(8, 0U)
  v.store_u16(12, 0)
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let vb = fs::pin_map(w, m)
      while vb.load_u32(8) == 0U {}
      vb.store_u32(0, 0xCAFEBABEU)
      while vb.load_u16(12) == 0 {}
      vb.store_u16(4, 0xABCD)
      let _ = fs::unpin_map(w, vb)
    })
    v.store_u32(8, 1U)
    while v.load_u32(0) == 0U {}
    if v.load_u32(0) != 0xCAFEBABEU { panic("spin u32 value mismatch") }
    v.store_u16(12, 1)
    while v.load_u16(4) == 0 {}
    if v.load_u16(4) != 0xABCD { panic("spin u16 value mismatch") }
  })
  let _ = fs::unpin_map(w, v)
  let _ = fs::unmap(w, m)
  io_println(w, "spin ok")
  0
}
PION
"$PIONC" build --release --emit-ssa "$TMP_DIR/map_xpkg.ssa" -o "$TMP_DIR/map_xpkg.exe" "$XPKG_DIR_ARG"
python3 -S - "$TMP_DIR/map_xpkg.ssa" <<'PY'
import re, sys
ssa = open(sys.argv[1]).read()
def fn_body(name):
    m = re.search(rf'^export function \S+ \$pion_pkg_\S+_fn_{name}\(.*?\n\}}', ssa, re.M | re.S)
    assert m, f"missing function {name}"
    return m.group(0)
for fn, op in [
    ("loop_sum_u32", "loadvuw"),
    ("loop_sum_u16", "loadvuh"),
    ("loop_put_u32", "storevw"),
    ("loop_put_u16", "storevh"),
]:
    b = fn_body(fn)
    assert re.search(rf'\b{op}\b', b), f"{fn} missing {op}:\n{b}"
    assert "pion_fs_std_map_" not in b and "MapView" not in b, f"{fn} did not inline MapView:\n{b}"
b32 = fn_body("same_fn_u32")
assert "storevw" in b32 and "loadvuw" in b32 and "pion_fs_std_map_" not in b32, b32
b16 = fn_body("same_fn_u16")
assert "storevh" in b16 and "loadvuh" in b16 and "pion_fs_std_map_" not in b16, b16
PY
SPIN_OUT=$("$TMP_DIR/map_xpkg.exe" | tr -d '\r')
expect_eq "map_xpkg spin-wait" "$SPIN_OUT" "spin ok"
echo "[SUMMARY] std/fs shared mapping: MapView --release cross-package inline (0 hot-path calls, anti-forwarding, u32/u16 spin-wait)"

# 17. A program that imports fs but maps nothing pays nothing for mappings:
#     its sections are as large as with a copy of fs that has none.
for V in with lean; do
  mkdir -p "$TMP_DIR/$V/fs/csrc" "$TMP_DIR/$V/ioerr/csrc" "$TMP_DIR/$V/use/src"
  cp "$ROOT_DIR/std/fs/pion.toml" "$TMP_DIR/$V/fs/"
  for _f in "$ROOT_DIR"/std/fs/*.pion; do
    case "$_f" in *_test.pion) continue ;; esac
    cp "$_f" "$TMP_DIR/$V/fs/"
  done
  cp "$ROOT_DIR/std/fs/csrc/"* "$TMP_DIR/$V/fs/csrc/"
  cp "$ROOT_DIR/std/ioerr/pion.toml" "$TMP_DIR/$V/ioerr/"
  for _f in "$ROOT_DIR"/std/ioerr/*.pion; do
    case "$_f" in *_test.pion) continue ;; esac
    cp "$_f" "$TMP_DIR/$V/ioerr/"
  done
  cp "$ROOT_DIR/std/ioerr/csrc/"* "$TMP_DIR/$V/ioerr/csrc/"
  printf '[package]\nname = "use"\nversion = "0.1.0"\n\n[dependencies]\nfs = { path = "../fs" }\n' > "$TMP_DIR/$V/use/pion.toml"
  cat > "$TMP_DIR/$V/use/src/main.pion" <<'PION'
import "fs"

pub fn main(w : World) -> Int {
  match fs::open_read(w, "none") {
    Ok(f) => {
      let _ = fs::try_lock_range_shared(w, f, 0L, 1L)
      let _ = fs::close(w, f)
    }
    Err(e) => io_println(w, e.message)
  }
  0
}
PION
done
rm "$TMP_DIR/lean/fs/shared_map.pion" "$TMP_DIR/lean/fs/csrc/fs_shared_map.h"
for F in fs_posix.c fs_win.c; do
  awk '/^\/\* ---- /{ skip = /shared mappings/ } !skip && !/fs_shared_map\.h/' "$ROOT_DIR/std/fs/csrc/$F" > "$TMP_DIR/lean/fs/csrc/$F"
  if grep -q pion_fs_std_unmap "$TMP_DIR/lean/fs/csrc/$F"; then fail "the lean $F still has mappings"; fi
done
sections() {
  "$PIONC" build --release -o "$TMP_DIR/$1.exe" "$TMP_DIR/$1/use" >&2
  _size=size
  command -v size >/dev/null 2>&1 || _size=llvm-size
  if [ "$(uname -s)" = Darwin ]; then
    "$_size" -m "$TMP_DIR/$1.exe" | awk '$1 == "Section" { printf "%s %s ", $2, $3 } END { printf "\n" }'
  else
    "$_size" -B "$TMP_DIR/$1.exe" | awk 'NR == 2 { print "text", $1, "data", $2, "bss", $3 }'
  fi
}
sections with > "$TMP_DIR/sec_with.out" 2>"$TMP_DIR/sec_with.err" &
SW_PID=$!
sections lean > "$TMP_DIR/sec_lean.out" 2>"$TMP_DIR/sec_lean.err" &
SL_PID=$!
SW_RC=0; wait "$SW_PID" || SW_RC=$?
SL_RC=0; wait "$SL_PID" || SL_RC=$?
cat "$TMP_DIR/sec_with.err" "$TMP_DIR/sec_lean.err" >&2
[ "$SW_RC" -eq 0 ] || fail "sections with build failed (rc=$SW_RC)"
[ "$SL_RC" -eq 0 ] || fail "sections lean build failed (rc=$SL_RC)"
WITH=""
LEAN=""
IFS= read -r WITH < "$TMP_DIR/sec_with.out" || true
IFS= read -r LEAN < "$TMP_DIR/sec_lean.out" || true
[ -n "$WITH" ] || fail "no section sizes"
if [ "$(uname -s)" = Darwin ]; then
  expect_eq "sections of a program without mappings" "$WITH" "$LEAN"
else
  # Removing dead mapping functions from fs_win.c/fs_posix.c can shift GCC's
  # unit-wide inlining/alignment of unrelated code by a few bytes (e.g. `with`
  # smaller than `lean`), so require exact data/bss, text <= lean, and zero
  # mapping error strings in the linked binary.
  python3 -S - "$WITH" "$LEAN" "$TMP_DIR/with.exe" <<'PY'
import sys
def parse(s):
    parts = s.split()
    assert len(parts) == 6 and parts[0] == "text" and parts[2] == "data" and parts[4] == "bss", s
    return int(parts[1]), int(parts[3]), int(parts[5])
wt, wd, wb = parse(sys.argv[1])
lt, ld, lb = parse(sys.argv[2])
if wd != ld or wb != lb or wt > lt:
    sys.stderr.write(f"FAIL: std/fs e2e: sections of a program without mappings\n--- got:\n{sys.argv[1]}\n--- want (text <=, data ==, bss ==):\n{sys.argv[2]}\n")
    sys.exit(1)
data = open(sys.argv[3], "rb").read()
for marker in (
    b"CreateFileMappingW failed",
    b"MapViewOfFile failed",
    b"UnmapViewOfFile failed",
    b"mmap failed",
    b"munmap failed",
):
    if marker in data:
        sys.stderr.write(f"FAIL: std/fs e2e: mapping string leaked into program without mappings: {marker!r}\n")
        sys.exit(1)
PY
fi
echo "[SUMMARY] std/fs e2e: a program without mappings: $WITH (lean without std/fs/shared_map.pion: $LEAN)"

echo "[PASS] std/fs e2e (World tests: find / find -L loop-safe / -maxdepth / prune, cp -r incl. read-only + links, rm -rf without leaving the tree, streaming hash, cross-process locks incl. killed holder, IoError kinds + ? in Result[_, String] callers; shell: copy_all, mv via move_path (rename / copy + remove across devices), create_dir_all and write_atomic raced between processes, write_atomic past RLIMIT_FSIZE, read_file of a FIFO, a named pipe client on Windows, SQLite byte-range lock interoperability, shared mappings between Pion and C processes)"
