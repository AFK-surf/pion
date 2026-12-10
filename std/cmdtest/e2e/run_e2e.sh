#!/bin/sh
set -eu

# std/cmdtest self-test (Linux, macOS, Windows MSYS2): std/cmdtest/e2e/app is
# a small CLI with `[test] build_bin = true` whose `test "..." (w : World)`
# blocks drive it through std/cmdtest (argv, env, cwd, stdin, exit codes,
# deadlines, interleaved output, snapshots, diffs, temp dirs).
PIONC="${1:-}"
if [ -z "$PIONC" ] || [ ! -x "$PIONC" ]; then
  echo "usage: $0 <path-to-pionc>" >&2
  exit 1
fi
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
"$PIONC" test "$ROOT_DIR/std/cmdtest/e2e/app"
echo "[PASS] std/cmdtest e2e (build_bin program under test: argv/env/cwd/stdin, exit codes, deadline kill, interleaved 2 MiB stdout+stderr, snapshots + redactions, line diffs, temp dirs)"
