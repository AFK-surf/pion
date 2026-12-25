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
link_ro() {
  # Symlink read-only inputs (works across filesystems, zero copy, never writes
  # through links since the script only writes docs_index.pion, omitted below).
  # Fall back to copying if symlinking fails (e.g. restricted filesystems).
  if ln -s "$1" "$2" 2>/dev/null; then
    return 0
  fi
  cp -R "$1" "$2"
}
for v in base a b both; do
  mkdir -p "$TMP/$v/scripts" "$TMP/$v/docs" "$TMP/$v/compiler/src/cli"
  cp "$ROOT_DIR/scripts/gen-docs-index.py" "$TMP/$v/scripts/"
  link_ro "$ROOT_DIR/SPEC.md" "$TMP/$v/SPEC.md"
  link_ro "$ROOT_DIR/README.md" "$TMP/$v/README.md"
  link_ro "$ROOT_DIR/compiler/src/core" "$TMP/$v/compiler/src/core"
  link_ro "$ROOT_DIR/std" "$TMP/$v/std"
  for f in "$ROOT_DIR"/docs/*; do
    base_f="$(basename -- "$f")"
    if [ "$base_f" = "pionc-docs.md" ]; then
      cp "$f" "$TMP/$v/docs/pionc-docs.md"
    else
      link_ro "$f" "$TMP/$v/docs/$base_f"
    fi
  done
  for f in "$ROOT_DIR"/compiler/src/cli/*; do
    base_f="$(basename -- "$f")"
    [ "$base_f" = "docs_index.pion" ] && continue
    link_ro "$f" "$TMP/$v/compiler/src/cli/$base_f"
  done
done
# Entry A in the first topic, entry B in the last one.
python3 -SI - "$TMP" "$ROOT_DIR/docs/pionc-docs.md" <<'EOF'
import os, sys
tmp, orig = sys.argv[1], sys.argv[2]
lines0 = open(orig, encoding="utf-8").read().split("\n")
def add_entry(lines, after_prefix, entry):
    out = list(lines)
    i = next(k for k, l in enumerate(out) if l.startswith(after_prefix))
    j = i + 1
    while j < len(out) and not out[j].startswith("#"):
        j += 1
    out[j:j] = entry.split("\n") + [""]
    return out
ea = "### merge_probe_a | - | - | Merge probe A\nBody of probe A."
eb = "### merge_probe_b | - | - | Merge probe B\nBody of probe B."
last = [l for l in lines0 if l.startswith("### ")][-1].split("|")[0]
variants = {
    "a": add_entry(lines0, "### fn |", ea),
    "b": add_entry(lines0, last, eb),
    "both": add_entry(add_entry(lines0, "### fn |", ea), last, eb),
}
for name, lines in variants.items():
    with open(os.path.join(tmp, name, "docs", "pionc-docs.md"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines))
EOF
PIDS=""
for v in base a b both; do
  python3 -SI "$TMP/$v/scripts/gen-docs-index.py" > /dev/null 2>"$TMP/gen_$v.err" &
  PIDS="$PIDS $v:$!"
done
for entry in $PIDS; do
  v="${entry%%:*}"
  pid="${entry#*:}"
  if ! wait "$pid"; then
    cat "$TMP/gen_$v.err" >&2
    fail "generate $v"
  fi
done
OUT=compiler/src/cli/docs_index.pion
cp "$TMP/a/$OUT" "$TMP/merged"
git merge-file "$TMP/merged" "$TMP/base/$OUT" "$TMP/b/$OUT" || fail "git merge-file reported conflicts"
cmp -s "$TMP/merged" "$TMP/both/$OUT" || fail "merged docs_index.pion differs from regenerating with both entries: $(diff "$TMP/merged" "$TMP/both/$OUT" | head -10)"
echo "[PASS] docs_index.pion: two independent additions merge to the regenerated file"
