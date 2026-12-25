#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
pionc=${1:-"$root/out/pionc_linux"}
python3 -S "$root/tests/e2e/diag_wasm_size/check.py" "$pionc"
