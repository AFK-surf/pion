#!/bin/sh
# Minimal self-hosted bootstrap for the agent_eval suite (no runtime
# sanitizer gates; scripts/bootstrap.sh is the full proof). Outputs land in
# <repo>/out (git-ignored).
set -eu
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
OUT_DIR="$ROOT_DIR/out"
mkdir -p "$OUT_DIR"
PION_SKIP_RT_TEST=1 sh "$ROOT_DIR/scripts/bootstrap.sh" --no-bench
echo "built $OUT_DIR/pionc2 ($(wc -c < "$OUT_DIR/pionc2" | tr -d ' ') bytes)"
