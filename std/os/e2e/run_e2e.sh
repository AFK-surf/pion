#!/bin/sh
set -eu

# std/os + std/proc inherit-mode cross-process E2E (Linux, macOS, Windows MSYS2):
# Unicode argv / env through the runtime, env_set/env_unset inheritance,
# std/proc argv quoting round trip, raw binary stdin, current_exe / pid,
# isatty over pipes and a PTY / ConPTY, Unicode chdir, real termination
# events (POSIX process-group signals, Windows console Ctrl+Break), the
# supervisor pattern (child_spawn_inherit + cleanup + 128 + sig) and
# exec_inherit stdio pass-through.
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
# Wasm32: allocator_stats / allocator_slab_class_stats link against the host
# stubs of runtime/pion_wasm_rt.mjs (all zero, no classes).
if command -v node > /dev/null 2>&1; then
  WASM_OUT=$("$PIONC" run --target wasm32 "$ROOT_DIR/std/os/e2e/wasm_alloc" | tr -d '\r')
  if [ "$WASM_OUT" != "wasm alloc stats 0 0 0 0 0 0 0 0 classes 0" ]; then
    echo "FAIL: std/os allocator stats on wasm32: '$WASM_OUT'" >&2
    exit 1
  fi
  echo "std/os allocator stats on wasm32: $WASM_OUT"
else
  echo "SKIP: std/os allocator stats on wasm32 (needs node)"
fi

echo "[PASS] std/os e2e (argv/env UTF-8, env_set/unset inheritance, argv quoting, binary stdin, current_exe/pid, isatty pipe+pty, Unicode chdir, termination events, supervisor 128+sig, exec_inherit stdio, allocator stats on wasm32)"
