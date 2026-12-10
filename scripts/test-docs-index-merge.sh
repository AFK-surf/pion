#!/bin/sh
# Self-test: two changes that each add an entry to docs/pionc-docs.md in
# different places produce generated compiler/src/cli/docs_index.pion files
# that `git merge-file` merges without conflict into exactly what
# regenerating with both entries writes (no counts in the generated file).
# (Entries added next to each other may still conflict, as any two edits of
# adjacent lines do.)
# usage: sh scripts/test-docs-index-merge.sh
set -eu
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
for v in base a b both; do
  mkdir -p "$TMP/$v/scripts" "$TMP/$v/compiler/src"
  cp "$ROOT_DIR/scripts/gen-docs-index.py" "$TMP/$v/scripts/"
  cp "$ROOT_DIR/SPEC.md" "$ROOT_DIR/README.md" "$TMP/$v/"
  cp -R "$ROOT_DIR/docs" "$TMP/$v/docs"
  cp -R "$ROOT_DIR/compiler/src/core" "$ROOT_DIR/compiler/src/cli" "$TMP/$v/compiler/src/"
  cp -R "$ROOT_DIR/std" "$TMP/$v/std"
done
# Entry A in the first topic, entry B in the last one.
add_entry() {
  # add_entry <root> <after-line-prefix> <entry text>
  python3 -I - "$1/docs/pionc-docs.md" "$2" "$3" <<'EOF'
import sys
p, after, entry = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(p).read().split("\n")
i = next(k for k, l in enumerate(lines) if l.startswith(after))
j = i + 1
while j < len(lines) and not lines[j].startswith("#"):
    j += 1
lines[j:j] = entry.split("\n") + [""]
open(p, "w").write("\n".join(lines))
EOF
}
EA='### merge_probe_a | - | - | Merge probe A
Body of probe A.'
EB='### merge_probe_b | - | - | Merge probe B
Body of probe B.'
add_entry "$TMP/a" "### fn |" "$EA"
add_entry "$TMP/both" "### fn |" "$EA"
LAST="$(grep '^### ' "$ROOT_DIR/docs/pionc-docs.md" | tail -1 | cut -d'|' -f1)"
add_entry "$TMP/b" "$LAST" "$EB"
add_entry "$TMP/both" "$LAST" "$EB"
for v in base a b both; do
  python3 -I "$TMP/$v/scripts/gen-docs-index.py" > /dev/null || fail "generate $v"
done
OUT=compiler/src/cli/docs_index.pion
cp "$TMP/a/$OUT" "$TMP/merged"
git merge-file "$TMP/merged" "$TMP/base/$OUT" "$TMP/b/$OUT" || fail "git merge-file reported conflicts"
cmp -s "$TMP/merged" "$TMP/both/$OUT" || fail "merged docs_index.pion differs from regenerating with both entries: $(diff "$TMP/merged" "$TMP/both/$OUT" | head -10)"
echo "[PASS] docs_index.pion: two independent additions merge to the regenerated file"
