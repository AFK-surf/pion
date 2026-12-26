#!/bin/sh
# The offline half of the CLI examples' checks. The online half,
# tests/e2e/cli_examples, fetches real pion-packages from GitHub and runs once a
# day (.github/workflows/ecosystem-online.yml). These read repository files only
# and build nothing, so they run once, in the Linux E2E list:
#   - the code blocks of docs/cli-guide.md are copies of the marked regions of
#     the code they show (scripts/guide-snippets.py);
#   - the five Pion implementations of benchmarks/cli_rosetta differ only in
#     argument parsing and fetch configuration (pion_same.py).
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
python3 -S "$root/scripts/guide-snippets.py" --self-test
python3 -S "$root/scripts/guide-snippets.py" --check
python3 -S "$root/benchmarks/cli_rosetta/pion_same.py" --self-test
python3 -S "$root/benchmarks/cli_rosetta/pion_same.py"
echo "[PASS] cli guide snippets + cli_rosetta implementations"
