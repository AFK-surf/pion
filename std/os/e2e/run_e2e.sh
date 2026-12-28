#!/bin/sh
set -eu

# std/os + std/proc inherit-mode cross-process E2E (Linux, macOS, Windows MSYS2):
# Unicode argv / env through the runtime, env_set/env_unset inheritance,
# std/proc argv quoting round trip, raw binary stdin, current_exe / pid,
# isatty over pipes and a PTY / ConPTY, Unicode chdir, real termination
# events (POSIX process-group signals, Windows console Ctrl+Break), the
# supervisor pattern (child_spawn_inherit + cleanup + 128 + sig) and
# exec_inherit stdio pass-through; and the CLI layer: 1 MiB binary
# stdout/stderr bytes in order with io_print, stdin_read / io_read_line
# interleaving, exit code + flush, known directories, USR1/USR2 to the own
# process group, SIGWINCH from a PTY resize (in the driver), EPIPE as Err and
# BufWriter syscall batching (below).
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

APP="$TMP_DIR/os_e2e.exe"
"$PIONC" build -o "$APP" "$ROOT_DIR/std/os/e2e/app"

OUT=$(printf 'hello-stdin' | PION_OS_E2E_SHELL='环境 ✓ ü' "$APP" drive "$TMP_DIR" '参数 ✓ ü' 2>"$TMP_DIR/stderr.txt" | tr -d '\r') || {
  echo "FAIL: std/os e2e driver exited non-zero" >&2
  printf '%s\n' "$OUT" >&2
  cat "$TMP_DIR/stderr.txt" >&2
  exit 1
}
EXPECT=$(printf 'before-inherit\nINHERIT_IN=hello-stdin\nafter-inherit\nstd_os_e2e ok')
if [ "$OUT" != "$EXPECT" ]; then
  echo "FAIL: std/os e2e stdout mismatch" >&2
  printf 'got:\n%s\n' "$OUT" >&2
  cat "$TMP_DIR/stderr.txt" >&2
  exit 1
fi
if [ "$(tr -d '\r' < "$TMP_DIR/stderr.txt")" != "INHERIT_ERR" ]; then
  echo "FAIL: std/os e2e stderr mismatch" >&2
  cat "$TMP_DIR/stderr.txt" >&2
  exit 1
fi
# stdout and stderr in one pipe, each written by a thread of its own: both get
# the Err. On Darwin the SIGPIPE goes to the process, where the other thread
# would take it.
epipe_both() {
  rm -f "$TMP_DIR/epipe.txt"
  "$APP" epipe-both "$TMP_DIR/epipe.txt" 2>&1 | head -c 10 > /dev/null
  [ "$(grep -c '^ERR:broken-pipe:' "$TMP_DIR/epipe.txt" 2>/dev/null || true)" = 2 ]
}
# A reader that goes away: stdout_write returns Err (EPIPE) instead of the
# process dying of SIGPIPE or writing on silently. Not on MSYS2: its pipes keep
# a read handle open while the native writer runs, so the writer just blocks;
# the in-process os_test case covers Windows (ERROR_NO_DATA).
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*)
    echo "SKIP: std/os e2e shell EPIPE pipelines (epipe, yes | head -1) on MSYS2 (BrokenPipe kind covered in-process by os_test.pion)"
    echo "SKIP: std/os e2e USR1/USR2 group delivery and PTY SIGWINCH (no such signals on Windows; the driver checks signal_notify returns Err)"
    ;;
  *)
    "$APP" epipe "$TMP_DIR/epipe.txt" | head -c 10 > /dev/null
    EPIPE_RES=$(cat "$TMP_DIR/epipe.txt" 2>/dev/null || true)
    case "$EPIPE_RES" in
      ERR:broken-pipe:*) ;;
      *)
        echo "FAIL: std/os stdout_write to a closed pipe: '$EPIPE_RES'" >&2
        exit 1
        ;;
    esac
    epipe_both || { echo "FAIL: std/os stdout and stderr in one closed pipe, a thread each: '$(cat "$TMP_DIR/epipe.txt" 2>/dev/null || true)'" >&2; exit 1; }
    # `yes | head -1`: the writer sees an IoError of kind BrokenPipe and exits 0.
    YES_OUT=$( { "$APP" yes; echo "$?" > "$TMP_DIR/yes.rc"; } | head -n 1)
    if [ "$YES_OUT" != "y" ] || [ "$(cat "$TMP_DIR/yes.rc")" != "0" ]; then
      echo "FAIL: std/os yes | head -1: out='$YES_OUT' rc=$(cat "$TMP_DIR/yes.rc" 2>/dev/null)" >&2
      exit 1
    fi
    ;;
esac

# stdin as a file: exit puts it back to the first byte the program did not take,
# so the next command of the group reads the rest (POSIX; as libc does for a C
# program). A directory and a closed descriptor are the end of input.
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) echo "SKIP: std/os e2e stdin offset after exit, stdin a directory or closed (POSIX)" ;;
  *)
    printf 'one\ntwo\nthree' > "$TMP_DIR/lines.txt"
    REST=$({ "$APP" first-line; cat; } < "$TMP_DIR/lines.txt")
    if [ "$REST" != "$(printf 'one\ntwo\nthree')" ]; then
      echo "FAIL: std/os stdin offset after exit: '$REST'" >&2
      exit 1
    fi
    NO_IN=$("$APP" first-line < "$TMP_DIR"; "$APP" first-line <&-)
    if [ "$NO_IN" != "$(printf 'none\nnone')" ]; then
      echo "FAIL: std/os io_read_line of a directory and of a closed stdin: '$NO_IN'" >&2
      exit 1
    fi
    ;;
esac

# A full disk: stdout on /dev/full (Linux only) fails every write with ENOSPC,
# which is StorageFull, for a direct write and for a BufWriter flush.
if [ "$(uname -s)" = Linux ] && [ -c /dev/full ]; then
  "$APP" full "$TMP_DIR/full.txt" > /dev/full
  FULL_RES=$(cat "$TMP_DIR/full.txt" 2>/dev/null || true)
  if [ "$FULL_RES" != "write=storage_full:28;flush=storage_full:28" ]; then
    echo "FAIL: std/os stdout on /dev/full: '$FULL_RES'" >&2
    exit 1
  fi
else
  echo "SKIP: std/os e2e stdout on /dev/full (Linux only; StorageFull from ENOSPC covered by the mapping table elsewhere)"
fi

# Wasm32: allocator_stats / allocator_slab_class_stats link against the host
# stubs of runtime/pion_wasm_rt.mjs (all zero, no classes), and target-info
# APIs compile to pure Pion with zero `pion_os_*` host imports.
if command -v node > /dev/null 2>&1; then
  WASM_MOD="$TMP_DIR/wasm_alloc.wasm"
  "$PIONC" build --target wasm32 -o "$WASM_MOD" "$ROOT_DIR/std/os/e2e/wasm_alloc"
  WASM_BAD_IMPORTS=$(node -e '
    const fs = require("fs");
    const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
    const bad = WebAssembly.Module.imports(mod).filter(i => i.name.startsWith("pion_os_"));
    if (bad.length > 0) console.log(bad.map(i => i.module + "." + i.name).join(","));
  ' "$WASM_MOD")
  if [ -n "$WASM_BAD_IMPORTS" ]; then
    echo "FAIL: std/os wasm32 unexpectedly imported: $WASM_BAD_IMPORTS" >&2
    exit 1
  fi
  WASM_OUT=$("$PIONC" run --target wasm32 "$ROOT_DIR/std/os/e2e/wasm_alloc" | tr -d '\r')
  WASM_EXPECT=$(printf 'wasm alloc stats 0 0 0 0 0 0 0 0 classes 0\nwasm target false wasm32 wasm32 1')
  if [ "$WASM_OUT" != "$WASM_EXPECT" ]; then
    echo "FAIL: std/os wasm32 output mismatch: '$WASM_OUT'" >&2
    exit 1
  fi
  echo "std/os wasm32: ok (zero pion_os_* imports)"
else
  echo "SKIP: std/os allocator stats and target info on wasm32 (needs node)"
fi

# `?` on an IoError in a Result[_, String] function (#into to String).
INTO_OUT=$("$APP" into | tr -d '\r')
if [ "$INTO_OUT" != "$(printf 'into-ok\nbw-into-ok')" ]; then
  echo "FAIL: std/os IoError #into: '$INTO_OUT'" >&2
  exit 1
fi

# BufWriter: 1,000,000 lines (11.9 MB) arrive intact, in 182 64 KiB writes.
"$APP" bw-lines 1000000 > "$TMP_DIR/bw.txt"
"$APP" bw-lines 1000 > "$TMP_DIR/bw1k.txt"
"$APP" println-lines 1000 | tr -d '\r' > "$TMP_DIR/pl1k.txt"
BW_LAST=$(tail -n 1 "$TMP_DIR/bw.txt" | tr -d '\r')
BW_COUNT=$(wc -l < "$TMP_DIR/bw.txt" | tr -d ' ')
if ! cmp -s "$TMP_DIR/bw1k.txt" "$TMP_DIR/pl1k.txt" || [ "$BW_LAST" != "line 999999" ] || [ "$BW_COUNT" != "1000000" ]; then
  echo "FAIL: std/os BufWriter output (last=$BW_LAST count=$BW_COUNT)" >&2
  exit 1
fi
# Linux strace only (MSYS2 ships an unrelated Cygwin strace without -c).
if [ "$(uname -s)" = "Linux" ] && command -v strace > /dev/null 2>&1 && strace -f -c -o /dev/null true > /dev/null 2>&1; then
  strace -f -c -e trace=write -o "$TMP_DIR/bw.strace" "$APP" bw-lines 1000000 > /dev/null
  BW_WRITES=$(awk '$NF == "write" { print $4 }' "$TMP_DIR/bw.strace")
  if [ -z "$BW_WRITES" ] || [ "$BW_WRITES" -gt 1000 ]; then
    echo "FAIL: std/os BufWriter made ${BW_WRITES:-?} write calls for 1,000,000 lines" >&2
    exit 1
  fi
  echo "std/os BufWriter: 1,000,000 lines in $BW_WRITES write(2) calls"
else
  echo "SKIP: std/os BufWriter write(2) count (needs Linux strace -c); output checked above"
fi

# Stress mode for the timing-dependent cases (signals to the own process
# group, PTY SIGWINCH, Windows Ctrl+Break, termination/notify install orders
# and resets, a reader that goes away): PION_OS_E2E_STRESS=<rounds>, default 1
# (each case once). CI sets it only on a pull request whose branch name
# contains `std-os` (scripts/e2e-stress-env.sh holds the rule for every std
# e2e stress loop), so a flake it shakes out cannot turn other PRs red.
IS_MSYS=0
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) IS_MSYS=1 ;; esac
STRESS="${PION_OS_E2E_STRESS:-1}"
case "$STRESS" in
  '' | *[!0-9]* | 0) echo "PION_OS_E2E_STRESS must be a positive integer, got '$STRESS'" >&2; exit 1 ;;
esac
if [ "$STRESS" -gt 1 ]; then
  STRESS_START=$(date +%s)
  STRESS_OUT=$("$APP" stress "$STRESS" | tr -d '\r')
  if [ "$STRESS_OUT" != "STRESS ok $STRESS" ]; then
    echo "FAIL: std/os stress ($STRESS rounds): $STRESS_OUT" >&2
    exit 1
  fi
  if [ "$IS_MSYS" = 0 ]; then
    R=0
    while [ "$R" -lt "$STRESS" ]; do
      rm -f "$TMP_DIR/epipe.txt" "$TMP_DIR/yes.rc"
      "$APP" epipe "$TMP_DIR/epipe.txt" | head -c 10 > /dev/null
      case "$(cat "$TMP_DIR/epipe.txt" 2>/dev/null || true)" in
        ERR:broken-pipe:*) ;;
        *) echo "FAIL: std/os stress round $R: epipe" >&2; exit 1 ;;
      esac
      epipe_both || { echo "FAIL: std/os stress round $R: epipe-both" >&2; exit 1; }
      YES_OUT=$( { "$APP" yes; echo "$?" > "$TMP_DIR/yes.rc"; } | head -n 1)
      if [ "$YES_OUT" != "y" ] || [ "$(cat "$TMP_DIR/yes.rc")" != "0" ]; then
        echo "FAIL: std/os stress round $R: yes | head -n 1" >&2
        exit 1
      fi
      R=$((R + 1))
    done
  fi
  echo "std/os stress: $STRESS rounds passed in $(( $(date +%s) - STRESS_START )) s"
fi

echo "[PASS] std/os e2e (argv/env UTF-8, env_set/unset inheritance, argv quoting, binary stdin, current_exe/pid, isatty pipe+pty, Unicode chdir, termination events, supervisor 128+sig, exec_inherit stdio, 1 MiB binary stdout/stderr, stdin chunk+line mix, exit while a thread reads stdin, read_line edges and 4 readers, exit flush, known dirs, USR1/USR2, PTY WINCH, EPIPE Err, BufWriter batching)"
