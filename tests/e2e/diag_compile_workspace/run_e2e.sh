#!/bin/sh
# `pionc build --diag-compile` on a manifest workspace with `c_sources`: the
# `ws_*` stages, the package wave and the compiled packages as units (cold
# `--jobs 1` and `--jobs 4`, warm `--jobs 4`; check.py).
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
pionc=${1:-"$root/out/pionc_linux"}
python3 -S "$root/tests/e2e/diag_compile_workspace/check.py" "$pionc"
