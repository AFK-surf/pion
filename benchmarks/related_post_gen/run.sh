#!/usr/bin/env bash
set -euo pipefail

# Reproducible runner for the zupat/related_post_gen benchmark in Pion.
#
# Usage:
#   PIONC=/path/to/pionc bash benchmarks/related_post_gen/run.sh [--quick | --full]
#
#   --quick : 5k (3 runs) + 20k (1 run) + verify all 6 Pion variants (default)
#   --full  : 5k (10 runs) + 20k (3 runs) + 60k (3 runs) + verify all 6 Pion variants

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PIONC="${PIONC:-pionc}"
MODE="${1:---quick}"

if ! command -v "$PIONC" >/dev/null 2>&1 && [ ! -x "$PIONC" ]; then
  echo "error: pionc not found (set PIONC=/path/to/pionc)" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion-related-post-gen.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/work"

VARIANTS=(
  "standard:related_posts_pion.json"
  "standard_con:related_posts_pion_con.json"
  "sparse_u64:related_posts_pion_sparse_u64.json"
  "sparse_u64_con:related_posts_pion_sparse_u64_con.json"
  "bitset:related_posts_pion_bitset.json"
  "bitset_con:related_posts_pion_bitset_con.json"
)

echo "=== Building 6 Pion variants (--release) ==="
for entry in "${VARIANTS[@]}"; do
  name="${entry%%:*}"
  "$PIONC" build --release -o "$WORK_DIR/bin/$name" "$SCRIPT_DIR/$name"
done
ls -lh "$WORK_DIR/bin/"

gen_correct() {
  local src_json="$1"
  python3 - "$src_json" "$WORK_DIR/correct_related.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
out = {}
for p in data:
    tset = set(p["tags"])
    out[p["_id"]] = sum(len(set(r["tags"]) & tset) for r in p["related"])
with open(sys.argv[2], "w") as f:
    json.dump(out, f)
PY
}

if [ "$MODE" = "--full" ]; then
  DATASETS=("5000:10" "20000:3" "60000:3")
else
  DATASETS=("5000:3" "20000:1")
fi

for ds in "${DATASETS[@]}"; do
  count="${ds%%:*}"
  runs="${ds#*:}"
  echo ""
  echo "=========================================="
  echo "DATASET: ${count} posts (${runs} runs)"
  echo "=========================================="
  python3 "$SCRIPT_DIR/gen_posts.py" "$count" "$WORK_DIR/posts.json"

  # Use standard single-core output as reference sum baseline, then cross-verify all variants.
  (cd "$WORK_DIR/work" && "$WORK_DIR/bin/standard" >/dev/null)
  gen_correct "$WORK_DIR/related_posts_pion.json"

  for entry in "${VARIANTS[@]}"; do
    name="${entry%%:*}"
    out_json="${entry#*:}"
    echo "--- Pion: $name ---"
    for ((r = 1; r <= runs; r++)); do
      (cd "$WORK_DIR/work" && "$WORK_DIR/bin/$name")
    done
    python3 "$SCRIPT_DIR/verify.py" "$WORK_DIR/$out_json"
  done
done
