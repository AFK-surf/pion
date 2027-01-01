#!/bin/sh
# E2E gate for `pionc lint` (single file, 2-round multi-file --fix + idempotency,
# E_* fail-fast, workspace + external ../path dep isolation, *_test.pion,
# [targets] inactive-file import protection, raw line count,
# symlink escape guard, zero-customization rejection, and real examples/).
set -eu
. "$(dirname -- "$0")/../lib.sh"

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
PIONC="${1:-}"
if [ -z "$PIONC" ]; then
  echo "usage: $0 <pionc>" >&2
  exit 1
fi
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$PION_CACHE_DIR"
e2e_seed_ccver "$PION_CACHE_DIR"

file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# 1. Single file: detect L_UNUSED_LOCAL + L_UNUSED_MUT + L_MAP_KEYS_LENGTH, --fix, and verify idempotency.
SINGLE="$TMP_DIR/single.pion"
wf > "$SINGLE" <<'EOF'
pub fn count(m : Map[Int, Int]) -> Int { m.keys().length() }
pub fn compute(x : Int) -> Int {
  let mut y = x + 1
  let dead = 99
  y
}
EOF

set +e
OUT1="$("$PIONC" lint --json "$SINGLE")"
RC1=$?
set -e
[ "$RC1" -ne 0 ] || { echo "FAIL: expected non-zero rc for single.pion: $OUT1" >&2; exit 1; }
printf '%s' "$OUT1" | grep -q '"code":"L_UNUSED_MUT"' || { echo "FAIL: missing L_UNUSED_MUT: $OUT1" >&2; exit 1; }
printf '%s' "$OUT1" | grep -q '"code":"L_UNUSED_LOCAL"' || { echo "FAIL: missing L_UNUSED_LOCAL: $OUT1" >&2; exit 1; }
printf '%s' "$OUT1" | grep -q '"code":"L_MAP_KEYS_LENGTH"' || { echo "FAIL: missing L_MAP_KEYS_LENGTH: $OUT1" >&2; exit 1; }

FIX1="$("$PIONC" lint --fix --json "$SINGLE")"
printf '%s' "$FIX1" | grep -q '"ok":true' || { echo "FAIL: single --fix not ok: $FIX1" >&2; exit 1; }
printf '%s' "$FIX1" | grep -q '"fixed":3' || { echo "FAIL: single --fix expected fixed:3: $FIX1" >&2; exit 1; }

grep -Fqx 'pub fn count(m : Map[Int, Int]) -> Int { m.length() }' "$SINGLE"

FIX2="$("$PIONC" lint --fix --json "$SINGLE")"
printf '%s' "$FIX2" | grep -q '"ok":true' || { echo "FAIL: single --fix idempotent not ok: $FIX2" >&2; exit 1; }
printf '%s' "$FIX2" | grep -q '"fixed":0' || { echo "FAIL: single --fix not idempotent: $FIX2" >&2; exit 1; }
printf '%s' "$FIX2" | grep -q '"files":\[\]' || { echo "FAIL: single --fix modified files on second run: $FIX2" >&2; exit 1; }

# 2. E_* compile error must fail fast without running lint or touching disk.
BAD_E="$TMP_DIR/bad_e.pion"
wf > "$BAD_E" <<'EOF'
pub fn broken() -> Int {
  let mut x = 1
  "not_int"
}
EOF
BAD_HASH_BEFORE="$(file_sha256 "$BAD_E" | awk '{print $1}')"
set +e
OUT_E="$("$PIONC" lint --fix --json "$BAD_E")"
RC_E=$?
set -e
[ "$RC_E" -ne 0 ] || { echo "FAIL: expected non-zero rc on E_* file: $OUT_E" >&2; exit 1; }
printf '%s' "$OUT_E" | grep -q '"code":"E_TYPE_MISMATCH"' || { echo "FAIL: expected E_TYPE_MISMATCH: $OUT_E" >&2; exit 1; }
if printf '%s' "$OUT_E" | grep -q '"code":"L_'; then
  echo "FAIL: lint must not emit L_* when E_* exists: $OUT_E" >&2
  exit 1
fi
BAD_HASH_AFTER="$(file_sha256 "$BAD_E" | awk '{print $1}')"
[ "$BAD_HASH_BEFORE" = "$BAD_HASH_AFTER" ] || { echo "FAIL: --fix touched disk on E_* file" >&2; exit 1; }

# 3. Zero-customization guard: unknown flags like --disable must be rejected.
set +e
"$PIONC" lint --disable L_UNUSED_LOCAL "$SINGLE" >/dev/null 2>&1
RC_DIS=$?
set -e
[ "$RC_DIS" -ne 0 ] || { echo "FAIL: pionc lint must reject --disable" >&2; exit 1; }

# 4. Workspace + external ../path dependency isolation + 2-round cross-file import --fix + *_test.pion.
EXT_DEP="$TMP_DIR/ext_dep"
mkdir -p "$EXT_DEP/src"
wf > "$EXT_DEP/pion.toml" <<'EOF'
[package]
name = "ext_dep"
version = "0.1.0"
EOF
wf > "$EXT_DEP/src/lib.pion" <<'EOF'
pub fn add(a : Int, b : Int) -> Int {
  let mut keep_dep_dirty = a + b
  let dep_unused = 123
  keep_dep_dirty
}
EOF
wf > "$EXT_DEP/src/lib_test.pion" <<'EOF'
test "ext dep test with lint issues" {
  let dep_test_unused = 456
  let _ = add(1, 2)
}
EOF
EXT_HASH_BEFORE="$(file_sha256 "$EXT_DEP/src/lib.pion" | awk '{print $1}')"

WS="$TMP_DIR/ws"
mkdir -p "$WS/app/src"
wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["app"]
EOF
wf > "$WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ext_dep = { path = "../../ext_dep" }
EOF
wf > "$WS/app/src/a.pion" <<'EOF'
import "ext_dep"

pub fn fa() -> Int {
  1
}
EOF
wf > "$WS/app/src/b.pion" <<'EOF'
pub fn fb() -> Int {
  ext_dep::add(2, 3)
}
EOF
wf > "$WS/app/src/app_test.pion" <<'EOF'
test "app test" {
  let test_unused = fa() + fb()
  let _ = 0
}
EOF

set +e
WS_OUT="$("$PIONC" lint --json "$WS")"
WS_RC=$?
set -e
[ "$WS_RC" -ne 0 ] || { echo "FAIL: expected lint issues in workspace app: $WS_OUT" >&2; exit 1; }
if printf '%s' "$WS_OUT" | grep -q 'ext_dep/src/'; then
  echo "FAIL: external ../path dependency must not be linted: $WS_OUT" >&2
  exit 1
fi
printf '%s' "$WS_OUT" | grep -q '"code":"L_IMPLICIT_IMPORT"' || { echo "FAIL: missing L_IMPLICIT_IMPORT: $WS_OUT" >&2; exit 1; }
printf '%s' "$WS_OUT" | grep -q '"code":"L_UNUSED_IMPORT"' || { echo "FAIL: missing L_UNUSED_IMPORT: $WS_OUT" >&2; exit 1; }
printf '%s' "$WS_OUT" | grep -q 'app_test.pion' || { echo "FAIL: selected package *_test.pion must be linted: $WS_OUT" >&2; exit 1; }

# 2-round transactional --fix: round 1 adds import to b.pion & fixes app_test.pion,
# round 2 removes unused import from a.pion.
WS_FIX1="$("$PIONC" lint --fix --json "$WS")"
printf '%s' "$WS_FIX1" | grep -q '"ok":true' || { echo "FAIL: workspace 2-round --fix failed: $WS_FIX1" >&2; exit 1; }
grep -q 'import "ext_dep"' "$WS/app/src/b.pion" || { echo "FAIL: b.pion missing inserted import" >&2; exit 1; }
if grep -q 'import "ext_dep"' "$WS/app/src/a.pion"; then
  echo "FAIL: a.pion unused import was not removed in round 2" >&2
  exit 1
fi
EXT_HASH_AFTER="$(file_sha256 "$EXT_DEP/src/lib.pion" | awk '{print $1}')"
[ "$EXT_HASH_BEFORE" = "$EXT_HASH_AFTER" ] || { echo "FAIL: --fix modified external dependency!" >&2; exit 1; }

WS_FIX2="$("$PIONC" lint --fix --json "$WS")"
printf '%s' "$WS_FIX2" | grep -q '"ok":true' || { echo "FAIL: workspace --fix idempotent not ok: $WS_FIX2" >&2; exit 1; }
printf '%s' "$WS_FIX2" | grep -q '"fixed":0' || { echo "FAIL: workspace --fix not idempotent: $WS_FIX2" >&2; exit 1; }

# 5. [targets] inactive file isolation & fmt-clean:
#    5a) Host-only `import "ext_dep" as Box` + shared `caller.pion` vs wasm-only local `struct Box`:
#        host `pionc lint --fix` MUST NEVER inject `import` into inactive `wasm_only.pion`
#        OR into shared `caller.pion` (must keep `wasm32` `pionc check` green!).
TGT_PKG="$TMP_DIR/tgt_pkg"
mkdir -p "$TGT_PKG/src"
wf > "$TGT_PKG/pion.toml" <<'EOF'
[package]
name = "tgt_pkg"
version = "0.1.0"

[dependencies]
ext_dep = { path = "../ext_dep" }

[targets]
"src/wasm_only.pion" = ["wasm32"]
"src/host_only.pion" = ["linux", "macos", "windows"]
EOF
wf > "$TGT_PKG/src/host_only.pion" <<'EOF'
import "ext_dep" as Box

pub fn host_fn() -> Int {
  Box::add(1, 2)
}
EOF
wf > "$TGT_PKG/src/caller.pion" <<'EOF'
pub fn call_box() -> Int {
  Box::add(3, 4)
}
EOF
wf > "$TGT_PKG/src/wasm_only.pion" <<'EOF'
struct Box { v : Int }

fn Box::add(a : Int, b : Int) -> Int {
  let b_val = Box::{ v: a + b }
  b_val.v
}

pub fn wasm_fn() -> Int {
  call_box()
}
EOF
WASM_HASH_BEFORE="$(file_sha256 "$TGT_PKG/src/wasm_only.pion")"
CALLER_HASH_BEFORE="$(file_sha256 "$TGT_PKG/src/caller.pion")"
set +e
TGT_FIX="$("$PIONC" lint --fix --json "$TGT_PKG")"
set -e
WASM_HASH_AFTER="$(file_sha256 "$TGT_PKG/src/wasm_only.pion")"
CALLER_HASH_AFTER="$(file_sha256 "$TGT_PKG/src/caller.pion")"
[ "$WASM_HASH_BEFORE" = "$WASM_HASH_AFTER" ] || { echo "FAIL: host lint --fix modified inactive wasm_only.pion!" >&2; exit 1; }
[ "$CALLER_HASH_BEFORE" = "$CALLER_HASH_AFTER" ] || { echo "FAIL: host lint --fix injected host-only import into shared caller.pion! $TGT_FIX" >&2; exit 1; }
"$PIONC" check --target wasm32 --json "$TGT_PKG" | grep -q '"ok":true' || { echo "FAIL: wasm32 check broken after host lint --fix!" >&2; exit 1; }

#    5b) Deleting sole unused import + multi-space `let mut  w` must pass `pionc fmt --check`.
FMT_PKG="$TMP_DIR/fmt_pkg"
mkdir -p "$FMT_PKG/src"
wf > "$FMT_PKG/pion.toml" <<'EOF'
[package]
name = "fmt_pkg"
version = "0.1.0"

[dependencies]
ext_dep = { path = "../ext_dep" }
EOF
wf > "$FMT_PKG/src/lib.pion" <<'EOF'
import "ext_dep"

pub fn host_fn() -> Int {
  let mut  w = 1
  w
}
EOF
FMT_FIX="$("$PIONC" lint --fix --json "$FMT_PKG")"
printf '%s' "$FMT_FIX" | grep -q '"ok":true' || { echo "FAIL: fmt_pkg --fix failed: $FMT_FIX" >&2; exit 1; }
FMT_AFTER="$("$PIONC" fmt --check --json "$FMT_PKG/src/lib.pion")"
[ "$FMT_AFTER" = '{"ok":true,"unformatted":[]}' ] || { echo "FAIL: lib.pion not fmt-clean after --fix: $FMT_AFTER" >&2; exit 1; }

#    5c) When an inactive target file fails to parse, conservatively forbid deleting ANY import.
TGT_BAD="$TMP_DIR/tgt_bad"
mkdir -p "$TGT_BAD/src"
wf > "$TGT_BAD/pion.toml" <<'EOF'
[package]
name = "tgt_bad"
version = "0.1.0"

[dependencies]
ext_dep = { path = "../ext_dep" }

[targets]
"src/broken_wasm.pion" = ["wasm32"]
EOF
wf > "$TGT_BAD/src/lib.pion" <<'EOF'
import "ext_dep"

pub fn host_fn() -> Int {
  1
}
EOF
wf > "$TGT_BAD/src/broken_wasm.pion" <<'EOF'
pub fn broken( {
EOF
set +e
TGT_BAD_FIX="$("$PIONC" lint --fix --json "$TGT_BAD")"
TGT_BAD_RC=$?
set -e
[ "$TGT_BAD_RC" -ne 0 ] || { echo "FAIL: expected L_UNUSED_IMPORT to remain on tgt_bad: $TGT_BAD_FIX" >&2; exit 1; }
grep -q 'import "ext_dep"' "$TGT_BAD/src/lib.pion" || { echo "FAIL: incomplete inactive target file failed to protect import!" >&2; exit 1; }

# 6. An exact 10000-line file must NOT trigger L_FILE_TOO_LONG.
LONG_PKG="$TMP_DIR/long_pkg"
mkdir -p "$LONG_PKG/src"
wf > "$LONG_PKG/pion.toml" <<'EOF'
[package]
name = "long_pkg"
version = "0.1.0"
EOF
python3 -S - "$LONG_PKG/src/lib.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    f.write("pub fn ok() -> Int {\n")
    for _ in range(9997):
        f.write("// pad\n")
    f.write("  1\n}\n")
PYEOF
LONG_OUT="$("$PIONC" lint --json "$LONG_PKG")"
[ "$LONG_OUT" = '{"ok":true,"diagnostics":[]}' ] || { echo "FAIL: 10000-line package failed: $LONG_OUT" >&2; exit 1; }

# 7. Symlink guards:
#    7a) Symlink pointing outside selected package must NOT be rewritten.
#    7b) Symlink pointing INSIDE selected package must NOT be replaced with regular file.
OUTSIDE_DIR="$TMP_DIR/outside"
SYM_PKG="$TMP_DIR/sym_pkg"
mkdir -p "$OUTSIDE_DIR" "$SYM_PKG/src"
wf > "$OUTSIDE_DIR/leak.pion" <<'EOF'
pub fn leaked() -> Int {
  let mut x = 1
  x
}
EOF
LEAK_HASH_BEFORE="$(file_sha256 "$OUTSIDE_DIR/leak.pion")"
wf > "$SYM_PKG/pion.toml" <<'EOF'
[package]
name = "sym_pkg"
version = "0.1.0"
EOF
wf > "$SYM_PKG/src/real.inc" <<'EOF'
pub fn inner_sym() -> Int {
  let mut y = 2
  y
}
EOF
INNER_HASH_BEFORE="$(file_sha256 "$SYM_PKG/src/real.inc")"
wf > "$SYM_PKG/src/main.pion" <<'EOF'
pub fn main() -> Int {
  leaked() + inner_sym()
}
EOF
ln -s "$OUTSIDE_DIR/leak.pion" "$SYM_PKG/src/leak.pion"
ln -s "real.inc" "$SYM_PKG/src/inner.pion"
set +e
SYM_CHK="$("$PIONC" lint --json "$SYM_PKG")"
"$PIONC" lint --fix --json "$SYM_PKG" >/dev/null
set -e
# Public JSON must strip edits for non-committable symlink targets.
if printf '%s' "$SYM_CHK" | grep -q '"edits"'; then
  echo "FAIL: public lint --json exposed edits for symlink targets: $SYM_CHK" >&2
  exit 1
fi
LEAK_HASH_AFTER="$(file_sha256 "$OUTSIDE_DIR/leak.pion")"
INNER_HASH_AFTER="$(file_sha256 "$SYM_PKG/src/real.inc")"
[ "$LEAK_HASH_BEFORE" = "$LEAK_HASH_AFTER" ] || { echo "FAIL: --fix wrote through outside symlink!" >&2; exit 1; }
[ -L "$SYM_PKG/src/inner.pion" ] || { echo "FAIL: --fix replaced in-package symlink with regular file!" >&2; exit 1; }
[ "$INNER_HASH_BEFORE" = "$INNER_HASH_AFTER" ] || { echo "FAIL: --fix modified in-package symlink target!" >&2; exit 1; }

# 8. P1-1: Alternating alias imports in same file: --fix must NOT change runtime output (11 vs 22).
ALT_DIR="$TMP_DIR/alt_pkg"
mkdir -p "$ALT_DIR/a/src" "$ALT_DIR/b/src" "$ALT_DIR/app/src"
wf > "$ALT_DIR/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
wf > "$ALT_DIR/a/src/lib.pion" <<'EOF'
pub fn num() -> Int { 11 }
EOF
wf > "$ALT_DIR/b/pion.toml" <<'EOF'
[package]
name = "b"
version = "0.1.0"
EOF
wf > "$ALT_DIR/b/src/lib.pion" <<'EOF'
pub fn num() -> Int { 22 }
EOF
wf > "$ALT_DIR/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
a = { path = "../a" }
b = { path = "../b" }
EOF
wf > "$ALT_DIR/app/src/main.pion" <<'EOF'
import "a" as d
import "b" as d
import "a" as d

pub fn main(w : World) -> Unit {
  io_println(w, d::num().to_string())
}
EOF
ALT_RUN_BEFORE="$("$PIONC" run "$ALT_DIR/app")"
[ "$ALT_RUN_BEFORE" = "11" ] || { echo "FAIL: alt_pkg expected 11 before fix, got $ALT_RUN_BEFORE" >&2; exit 1; }
set +e
"$PIONC" lint --fix --json "$ALT_DIR/app" >/dev/null
set -e
ALT_RUN_AFTER="$("$PIONC" run "$ALT_DIR/app")"
[ "$ALT_RUN_AFTER" = "11" ] || { echo "FAIL: alt_pkg semantics changed after --fix ($ALT_RUN_BEFORE -> $ALT_RUN_AFTER)!" >&2; exit 1; }

# 9. P1-2: Partial write failure rolls back earlier committed files to initial snapshots (non-root).
if [ "$(id -u)" -ne 0 ]; then
  RB_PKG="$TMP_DIR/rb_pkg"
  mkdir -p "$RB_PKG/src"
  wf > "$RB_PKG/pion.toml" <<'EOF'
[package]
name = "rb_pkg"
version = "0.1.0"
EOF
  wf > "$RB_PKG/a.pion" <<'EOF'
pub fn fa() -> Int {
  let mut x = 1
  x
}
EOF
  wf > "$RB_PKG/src/b.pion" <<'EOF'
pub fn fb() -> Int {
  let mut y = 2
  y
}
EOF
  RB_A_BEFORE="$(file_sha256 "$RB_PKG/a.pion")"
  RB_B_BEFORE="$(file_sha256 "$RB_PKG/src/b.pion")"
  chmod 555 "$RB_PKG/src"
  set +e
  "$PIONC" lint --fix --json "$RB_PKG" >/dev/null
  RB_RC=$?
  set -e
  chmod 755 "$RB_PKG/src"
  [ "$RB_RC" -ne 0 ] || { echo "FAIL: expected write failure on read-only dir" >&2; exit 1; }
  RB_A_AFTER="$(file_sha256 "$RB_PKG/a.pion")"
  RB_B_AFTER="$(file_sha256 "$RB_PKG/src/b.pion")"
  [ "$RB_A_BEFORE" = "$RB_A_AFTER" ] || { echo "FAIL: rollback did not restore a.pion after b.pion write failure!" >&2; exit 1; }
  [ "$RB_B_BEFORE" = "$RB_B_AFTER" ] || { echo "FAIL: read-only b.pion changed unexpectedly!" >&2; exit 1; }
fi

# 10. P2-2: Production vs test semantic isolation: test `fn panic` must NOT mask prod L_UNREACHABLE_CODE.
ISO_PKG="$TMP_DIR/iso_pkg"
mkdir -p "$ISO_PKG/src"
wf > "$ISO_PKG/pion.toml" <<'EOF'
[package]
name = "iso_pkg"
version = "0.1.0"
EOF
wf > "$ISO_PKG/src/lib.pion" <<'EOF'
pub fn boom() -> Int {
  panic("fatal")
  42
}
EOF
wf > "$ISO_PKG/src/lib_test.pion" <<'EOF'
fn panic(_s : String) -> Unit {
  ()
}

test "shadow" {
  panic("ok")
}
EOF
set +e
ISO_OUT="$("$PIONC" lint --json "$ISO_PKG")"
ISO_RC=$?
set -e
[ "$ISO_RC" -ne 0 ] || { echo "FAIL: expected L_UNREACHABLE_CODE in iso_pkg: $ISO_OUT" >&2; exit 1; }
printf '%s' "$ISO_OUT" | grep -q '"code":"L_UNREACHABLE_CODE"' || { echo "FAIL: test fn panic masked prod L_UNREACHABLE_CODE: $ISO_OUT" >&2; exit 1; }

# 11. CLI guards, commit-lock failure, nested sub-packages, and E_* edit filtering:
#     CLI edge guards, lock failure fail-closed, nested sub-package isolation,
#     E_* symlink edit stripping, and all 4 `--fix --json` argument error schemas.
EMPTY_DIR="$TMP_DIR/empty_dir"
mkdir -p "$EMPTY_DIR"
set +e
EMPTY_OUT="$("$PIONC" lint --json "$EMPTY_DIR")"
EMPTY_RC=$?
EMPTY_FIX_OUT="$("$PIONC" lint --fix --json "$EMPTY_DIR")"
EMPTY_FIX_RC=$?
MIX_OUT="$("$PIONC" lint --json "$ISO_PKG" "$SINGLE")"
MIX_RC=$?
ARG_ERR1="$("$PIONC" lint --fix --json --target)"
ARG_RC1=$?
ARG_ERR2="$("$PIONC" lint --fix --json --target=bogus "$SINGLE")"
ARG_RC2=$?
ARG_ERR3="$("$PIONC" lint --fix --json --bad-opt "$SINGLE")"
ARG_RC3=$?
ARG_ERR4="$(cd "$EMPTY_DIR" && "$PIONC" lint --fix --json)"
ARG_RC4=$?
set -e
[ "$EMPTY_RC" -ne 0 ] || { echo "FAIL: empty directory must not return ok:true: $EMPTY_OUT" >&2; exit 1; }
[ "$EMPTY_FIX_RC" -ne 0 ] || { echo "FAIL: --fix on empty directory must fail: $EMPTY_FIX_OUT" >&2; exit 1; }
[ "$MIX_RC" -ne 0 ] || { echo "FAIL: mixing manifest root with multiple targets must fail: $MIX_OUT" >&2; exit 1; }
for ERR_PAIR in "$ARG_RC1|$ARG_ERR1" "$ARG_RC2|$ARG_ERR2" "$ARG_RC3|$ARG_ERR3" "$ARG_RC4|$ARG_ERR4" "$EMPTY_FIX_RC|$EMPTY_FIX_OUT"; do
  ERC="${ERR_PAIR%%|*}"
  EJSON="${ERR_PAIR#*|}"
  [ "$ERC" -ne 0 ] || { echo "FAIL: expected non-zero rc: $EJSON" >&2; exit 1; }
  printf '%s' "$EJSON" | grep -q '"fixed":0' || { echo "FAIL: --fix --json error missing fixed:0: $EJSON" >&2; exit 1; }
  printf '%s' "$EJSON" | grep -q '"files":\[\]' || { echo "FAIL: --fix --json error missing files:[]: $EJSON" >&2; exit 1; }
  printf '%s' "$EJSON" | grep -q '"diagnostics":\[\]' || { echo "FAIL: --fix --json error missing diagnostics:[]: $EJSON" >&2; exit 1; }
done

# Unwritable/file PION_CACHE_DIR must fail closed before writing any source file.
LOCK_FILE_BLOCKER="$TMP_DIR/not_a_dir"
printf 'blocker\n' > "$LOCK_FILE_BLOCKER"
LOCK_SRC="$TMP_DIR/lock_src.pion"
wf > "$LOCK_SRC" <<'EOF'
pub fn f() -> Int {
  let mut x = 1
  x
}
EOF
LOCK_HASH_BEFORE="$(file_sha256 "$LOCK_SRC")"
set +e
LOCK_OUT="$(PION_CACHE_DIR="$LOCK_FILE_BLOCKER" "$PIONC" lint --fix --json "$LOCK_SRC")"
LOCK_RC=$?
set -e
[ "$LOCK_RC" -ne 0 ] || { echo "FAIL: lock acquisition failure must exit non-zero: $LOCK_OUT" >&2; exit 1; }
printf '%s' "$LOCK_OUT" | grep -q '"fixed":0' || { echo "FAIL: lock failure must report fixed:0: $LOCK_OUT" >&2; exit 1; }
LOCK_HASH_AFTER="$(file_sha256 "$LOCK_SRC")"
[ "$LOCK_HASH_BEFORE" = "$LOCK_HASH_AFTER" ] || { echo "FAIL: lock failure still modified source file!" >&2; exit 1; }

# Nested sub-package (`outer/src/pion.toml`) must NOT be owned/linted by `outer`.
OUTER_PKG="$TMP_DIR/outer_pkg"
mkdir -p "$OUTER_PKG/src"
wf > "$OUTER_PKG/pion.toml" <<'EOF'
[package]
name = "outer_pkg"
version = "0.1.0"
EOF
wf > "$OUTER_PKG/lib.pion" <<'EOF'
pub fn outer_ok() -> Int {
  1
}
EOF
wf > "$OUTER_PKG/src/pion.toml" <<'EOF'
[package]
name = "nested_pkg"
version = "0.1.0"
EOF
wf > "$OUTER_PKG/src/nested.pion" <<'EOF'
pub fn nested_dirty() -> Int {
  let mut unused_mut = 7
  unused_mut
}
EOF
OUTER_OUT="$("$PIONC" lint --json "$OUTER_PKG")"
[ "$OUTER_OUT" = '{"ok":true,"diagnostics":[]}' ] || { echo "FAIL: nested src/pion.toml leaked into outer lint: $OUTER_OUT" >&2; exit 1; }

# E_* diagnostics on symlink targets must also strip non-committable edits.
SYM_E_REAL="$TMP_DIR/sym_e_real.pion"
wf > "$SYM_E_REAL" <<'EOF'
pub fn bad() -> Int {
  let x = 1
  x = 2
  x
}
EOF
SYM_E_LINK="$TMP_DIR/sym_e_link.pion"
ln -s "$SYM_E_REAL" "$SYM_E_LINK"
set +e
SYM_E_OUT="$("$PIONC" lint --json "$SYM_E_LINK")"
SYM_E_RC=$?
set -e
[ "$SYM_E_RC" -ne 0 ] || { echo "FAIL: expected E_* on sym_e_link" >&2; exit 1; }
printf '%s' "$SYM_E_OUT" | grep -q '"code":"E_TYPE_MISMATCH"' || { echo "FAIL: missing E_TYPE_MISMATCH: $SYM_E_OUT" >&2; exit 1; }
if printf '%s' "$SYM_E_OUT" | grep -q '"edits"'; then
  echo "FAIL: E_* on symlink must strip edits: $SYM_E_OUT" >&2
  exit 1
fi

# Symlink caller regression: main calling a function defined in an out-of-package symlink must
# type-check identically to `pionc check` (0 spurious E_*) while not linting the symlink.
SYM_CALL_OUTSIDE="$TMP_DIR/sym_call_outside.pion"
wf > "$SYM_CALL_OUTSIDE" <<'EOF'
pub fn leaked() -> Int {
  let mut unused_outside = 7
  unused_outside
}
EOF
SYM_CALL_PKG="$TMP_DIR/sym_call_pkg"
mkdir -p "$SYM_CALL_PKG/src"
wf > "$SYM_CALL_PKG/pion.toml" <<'EOF'
[package]
name = "sym_call_pkg"
version = "0.1.0"
EOF
ln -s "$SYM_CALL_OUTSIDE" "$SYM_CALL_PKG/src/leak.pion"
wf > "$SYM_CALL_PKG/src/main.pion" <<'EOF'
pub fn main() -> Int {
  leaked()
}
EOF
"$PIONC" check "$SYM_CALL_PKG" >/dev/null
SYM_CALL_OUT="$("$PIONC" lint --json "$SYM_CALL_PKG")"
[ "$SYM_CALL_OUT" = '{"ok":true,"diagnostics":[]}' ] || { echo "FAIL: symlink caller regression: $SYM_CALL_OUT" >&2; exit 1; }

# Nested sub-package boundary regression: when `src/pion.toml` exists, `src/` is
# an independent sub-package, so neither `pionc check` nor `pionc lint` reads
# `src/nested.pion` (both report undefined `nested_dirty`, with no `L_UNUSED_MUT`).
OUTER_CALL_PKG="$TMP_DIR/outer_call_pkg"
mkdir -p "$OUTER_CALL_PKG/src"
wf > "$OUTER_CALL_PKG/pion.toml" <<'EOF'
[package]
name = "outer_call_pkg"
version = "0.1.0"
EOF
wf > "$OUTER_CALL_PKG/lib.pion" <<'EOF'
pub fn outer_ok() -> Int {
  nested_dirty()
}
EOF
wf > "$OUTER_CALL_PKG/src/pion.toml" <<'EOF'
[package]
name = "nested_call_pkg"
version = "0.1.0"
EOF
wf > "$OUTER_CALL_PKG/src/nested.pion" <<'EOF'
pub fn nested_dirty() -> Int {
  let mut unused_mut = 7
  unused_mut
}
EOF
set +e
"$PIONC" check "$OUTER_CALL_PKG" >/dev/null
OUTER_CHK_RC=$?
OUTER_CALL_OUT="$("$PIONC" lint --json "$OUTER_CALL_PKG")"
OUTER_LINT_RC=$?
set -e
[ "$OUTER_CHK_RC" -ne 0 ] || { echo "FAIL: expected check to stop at src/pion.toml" >&2; exit 1; }
[ "$OUTER_LINT_RC" -ne 0 ] || { echo "FAIL: expected lint to stop at src/pion.toml" >&2; exit 1; }
printf '%s' "$OUTER_CALL_OUT" | grep -q 'nested_dirty' || { echo "FAIL: expected undefined nested_dirty: $OUTER_CALL_OUT" >&2; exit 1; }
! printf '%s' "$OUTER_CALL_OUT" | grep -q 'L_UNUSED_MUT' || { echo "FAIL: nested src/pion.toml leaked L_UNUSED_MUT: $OUTER_CALL_OUT" >&2; exit 1; }

# Normal writable package file with E_TYPE_MISMATCH must retain machine edits.
OWN_E_PKG="$TMP_DIR/own_e_pkg"
mkdir -p "$OWN_E_PKG/src"
wf > "$OWN_E_PKG/pion.toml" <<'EOF'
[package]
name = "own_e_pkg"
version = "0.1.0"
EOF
wf > "$OWN_E_PKG/src/main.pion" <<'EOF'
pub fn bad() -> Int {
  let x = 1
  x = 2
  x
}
EOF
set +e
OWN_E_OUT="$("$PIONC" lint --json "$OWN_E_PKG")"
OWN_E_RC=$?
set -e
[ "$OWN_E_RC" -ne 0 ] || { echo "FAIL: expected E_* on own_e_pkg" >&2; exit 1; }
printf '%s' "$OWN_E_OUT" | grep -q '"code":"E_TYPE_MISMATCH"' || { echo "FAIL: missing E_TYPE_MISMATCH on own_e_pkg: $OWN_E_OUT" >&2; exit 1; }
printf '%s' "$OWN_E_OUT" | grep -q '"edits":\[{' || { echo "FAIL: writable package file lost E_* machine edits: $OWN_E_OUT" >&2; exit 1; }

# Cross-target `[targets]` safety: all 3 counterexamples must still pass
# `pionc check --target wasm32` after host `pionc lint --fix`.
# Case 1: host-only file (no inactive target file) + shared caller with local `Box::num()`
#         where wasm dep has conflicting signature.
CT1_DIR="$TMP_DIR/ct1"
mkdir -p "$CT1_DIR/dep/src" "$CT1_DIR/app/src"
wf > "$CT1_DIR/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"

[targets]
"src/native.pion" = ["native"]
"src/wasm.pion" = ["wasm32"]
EOF
wf > "$CT1_DIR/dep/src/native.pion" <<'EOF'
pub fn num() -> Int { 1 }
EOF
wf > "$CT1_DIR/dep/src/wasm.pion" <<'EOF'
pub fn num() -> String { "one" }
EOF
wf > "$CT1_DIR/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }

[targets]
"src/host.pion" = ["native"]
EOF
wf > "$CT1_DIR/app/src/host.pion" <<'EOF'
import "dep" as Box

pub fn host_fn() -> Int { Box::num() }
EOF
wf > "$CT1_DIR/app/src/caller.pion" <<'EOF'
pub struct Box { v : Int }
pub fn Box::num() -> Int { 2 }
pub fn call_num() -> Int { Box::num() }
EOF
"$PIONC" check "$CT1_DIR/app" >/dev/null
"$PIONC" check --target wasm32 "$CT1_DIR/app" >/dev/null
set +e
"$PIONC" lint --fix --json "$CT1_DIR/app" >/dev/null
set -e
"$PIONC" check "$CT1_DIR/app" >/dev/null
"$PIONC" check --target wasm32 "$CT1_DIR/app" >/dev/null

# Case 2: unconditional `one as Box` + wasm `two as Box` + shared caller.
CT2_DIR="$TMP_DIR/ct2"
mkdir -p "$CT2_DIR/one/src" "$CT2_DIR/two/src" "$CT2_DIR/app/src"
wf > "$CT2_DIR/one/pion.toml" <<'EOF'
[package]
name = "one"
version = "0.1.0"
EOF
wf > "$CT2_DIR/one/src/lib.pion" <<'EOF'
pub fn num() -> Int { 1 }
EOF
wf > "$CT2_DIR/two/pion.toml" <<'EOF'
[package]
name = "two"
version = "0.1.0"
EOF
wf > "$CT2_DIR/two/src/lib.pion" <<'EOF'
pub fn num() -> String { "two" }
EOF
wf > "$CT2_DIR/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
one = { path = "../one" }
two = { path = "../two" }

[targets]
"src/native.pion" = ["native"]
"src/wasm.pion" = ["wasm32"]
EOF
wf > "$CT2_DIR/app/src/native.pion" <<'EOF'
import "one" as Box

pub fn accept(x : Int) -> Int { x }
EOF
wf > "$CT2_DIR/app/src/wasm.pion" <<'EOF'
import "two" as Box

pub fn accept(x : String) -> Int { x.length() }
EOF
wf > "$CT2_DIR/app/src/caller.pion" <<'EOF'
pub fn call_it() -> Int { accept(Box::num()) }
EOF
"$PIONC" check "$CT2_DIR/app" >/dev/null
"$PIONC" check --target wasm32 "$CT2_DIR/app" >/dev/null
set +e
"$PIONC" lint --fix --json "$CT2_DIR/app" >/dev/null
set -e
"$PIONC" check "$CT2_DIR/app" >/dev/null
"$PIONC" check --target wasm32 "$CT2_DIR/app" >/dev/null

# Case 3: shared caller `let mut s; s.call()` where native takes `self` and wasm takes `mut self`.
CT3_DIR="$TMP_DIR/ct3"
mkdir -p "$CT3_DIR/dep/src" "$CT3_DIR/app/src"
wf > "$CT3_DIR/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"

[targets]
"src/native.pion" = ["native"]
"src/wasm.pion" = ["wasm32"]
EOF
wf > "$CT3_DIR/dep/src/native.pion" <<'EOF'
pub struct State { mut v : Int }
pub fn State::mk() -> State { State::{ v: 1 } }
pub fn State::call(self : State) -> Int { self.v }
EOF
wf > "$CT3_DIR/dep/src/wasm.pion" <<'EOF'
pub struct State { mut v : Int }
pub fn State::mk() -> State { State::{ v: 1 } }
pub fn State::call(mut self : State) -> Int {
  self.v = self.v + 1
  self.v
}
EOF
wf > "$CT3_DIR/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
wf > "$CT3_DIR/app/src/caller.pion" <<'EOF'
import "dep"

pub fn run() -> Int {
  let mut s = dep::State::mk()
  s.call()
}
EOF
"$PIONC" check "$CT3_DIR/app" >/dev/null
"$PIONC" check --target wasm32 "$CT3_DIR/app" >/dev/null
CT3_OUT="$("$PIONC" lint --fix --json "$CT3_DIR/app")"
printf '%s' "$CT3_OUT" | grep -q '"ok":true' || { echo "FAIL: CT3 cross-target mut self should lint clean: $CT3_OUT" >&2; exit 1; }
"$PIONC" check "$CT3_DIR/app" >/dev/null
"$PIONC" check --target wasm32 "$CT3_DIR/app" >/dev/null

# Case 4a: own [targets] where host returns StringBuilder and wasm returns Int — idiom edits suppressed.
CT4A_DIR="$TMP_DIR/ct4a"
mkdir -p "$CT4A_DIR/src"
wf > "$CT4A_DIR/pion.toml" <<'EOF'
[package]
name = "ct4a"
version = "0.1.0"

[targets]
"src/host.pion" = ["native"]
"src/wasm.pion" = ["wasm32"]
EOF
wf > "$CT4A_DIR/src/host.pion" <<'EOF'
pub fn make() -> StringBuilder { StringBuilder() }
EOF
wf > "$CT4A_DIR/src/wasm.pion" <<'EOF'
pub fn make() -> Int { 7 }
EOF
wf > "$CT4A_DIR/src/shared.pion" <<'EOF'
pub fn size() -> Int { make().to_string().length() }
EOF
"$PIONC" check "$CT4A_DIR" >/dev/null
"$PIONC" check --target wasm32 "$CT4A_DIR" >/dev/null
set +e
CT4A_OUT="$("$PIONC" lint --fix --json "$CT4A_DIR")"
CT4A_RC=$?
set -e
[ "$CT4A_RC" -eq 1 ] || { echo "FAIL: CT4A expected rc 1 (diag-only), got $CT4A_RC: $CT4A_OUT" >&2; exit 1; }
python3 -S - "$CT4A_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d.get("fixed") == 0, f"CT4A must not auto-fix cross-target idiom: {d}"
ds = [x for x in d.get("diagnostics", []) if x.get("code") == "L_SB_TO_STRING_LENGTH"]
assert len(ds) == 1 and not ds[0].get("edits"), f"CT4A expected diag-only L_SB_TO_STRING_LENGTH: {d}"
PYEOF
"$PIONC" check "$CT4A_DIR" >/dev/null
"$PIONC" check --target wasm32 "$CT4A_DIR" >/dev/null

# Case 4b: dependency [targets] where dep returns StringBuilder on host and Int on wasm — idiom edits suppressed.
CT4B_DIR="$TMP_DIR/ct4b"
mkdir -p "$CT4B_DIR/dep/src" "$CT4B_DIR/app/src"
wf > "$CT4B_DIR/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"

[targets]
"src/host.pion" = ["native"]
"src/wasm.pion" = ["wasm32"]
EOF
wf > "$CT4B_DIR/dep/src/host.pion" <<'EOF'
pub fn make() -> StringBuilder { StringBuilder() }
EOF
wf > "$CT4B_DIR/dep/src/wasm.pion" <<'EOF'
pub fn make() -> Int { 7 }
EOF
wf > "$CT4B_DIR/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
wf > "$CT4B_DIR/app/src/caller.pion" <<'EOF'
import "dep"

pub fn size() -> Int { dep::make().to_string().length() }
EOF
"$PIONC" check "$CT4B_DIR/app" >/dev/null
"$PIONC" check --target wasm32 "$CT4B_DIR/app" >/dev/null
set +e
CT4B_OUT="$("$PIONC" lint --fix --json "$CT4B_DIR/app")"
CT4B_RC=$?
set -e
[ "$CT4B_RC" -eq 1 ] || { echo "FAIL: CT4B expected rc 1 (diag-only), got $CT4B_RC: $CT4B_OUT" >&2; exit 1; }
python3 -S - "$CT4B_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d.get("fixed") == 0, f"CT4B must not auto-fix dep cross-target idiom: {d}"
ds = [x for x in d.get("diagnostics", []) if x.get("code") == "L_SB_TO_STRING_LENGTH"]
assert len(ds) == 1 and not ds[0].get("edits"), f"CT4B expected diag-only L_SB_TO_STRING_LENGTH: {d}"
PYEOF
"$PIONC" check "$CT4B_DIR/app" >/dev/null
"$PIONC" check --target wasm32 "$CT4B_DIR/app" >/dev/null

# Case 4c: own [targets] where native returns Unit and wasm32 returns Result — L_REDUNDANT_DISCARD edits suppressed.
CT4C_DIR="$TMP_DIR/ct4c"
mkdir -p "$CT4C_DIR/src"
wf > "$CT4C_DIR/pion.toml" <<'EOF'
[package]
name = "ct4c"
version = "0.1.0"

[targets]
"src/host.pion" = ["native"]
"src/wasm.pion" = ["wasm32"]
EOF
wf > "$CT4C_DIR/src/host.pion" <<'EOF'
pub fn make() -> Unit { () }
EOF
wf > "$CT4C_DIR/src/wasm.pion" <<'EOF'
pub fn make() -> Result[Int, String] { Ok(7) }
EOF
wf > "$CT4C_DIR/src/shared.pion" <<'EOF'
pub fn run() -> Unit {
  let _ = make()
  make() |> ignore
  ()
}
EOF
"$PIONC" check "$CT4C_DIR" >/dev/null
"$PIONC" check --target wasm32 "$CT4C_DIR" >/dev/null
set +e
CT4C_OUT="$("$PIONC" lint --fix --json "$CT4C_DIR")"
CT4C_RC=$?
set -e
[ "$CT4C_RC" -eq 1 ] || { echo "FAIL: CT4C expected rc 1 (diag-only), got $CT4C_RC: $CT4C_OUT" >&2; exit 1; }
python3 -S - "$CT4C_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d.get("fixed") == 0, f"CT4C must not auto-fix cross-target L_REDUNDANT_DISCARD: {d}"
ds = [x for x in d.get("diagnostics", []) if x.get("code") == "L_REDUNDANT_DISCARD"]
assert len(ds) == 2 and all(not x.get("edits") for x in ds), f"CT4C expected 2 diag-only L_REDUNDANT_DISCARD: {d}"
PYEOF
"$PIONC" check "$CT4C_DIR" >/dev/null
"$PIONC" check --target wasm32 "$CT4C_DIR" >/dev/null

# Lockfile read-only guarantee: `pionc lint` and `pionc lint --fix` must NEVER create or modify `pion.lock`.
GIT_DEP="$TMP_DIR/git_dep_repo"
mkdir -p "$GIT_DEP/src"
wf > "$GIT_DEP/pion.toml" <<'EOF'
[package]
name = "git_dep"
version = "0.1.0"
EOF
wf > "$GIT_DEP/src/lib.pion" <<'EOF'
pub fn answer() -> Int { 42 }
EOF
git -C "$GIT_DEP" init -q
git -C "$GIT_DEP" config user.name "Test"
git -C "$GIT_DEP" config user.email "test@example.com"
git -C "$GIT_DEP" add -A
git -C "$GIT_DEP" commit -q -m "init"

GIT_APP="$TMP_DIR/git_app"
mkdir -p "$GIT_APP/src"
wf > "$GIT_APP/pion.toml" <<EOF
[package]
name = "git_app"
version = "0.1.0"

[dependencies]
git_dep = { git = "file://$GIT_DEP" }
EOF
wf > "$GIT_APP/src/main.pion" <<'EOF'
import "git_dep"

pub fn main() -> Int {
  let x = git_dep::answer()
  x = 1
  x
}
EOF
set +e
"$PIONC" lint --fix --json "$GIT_APP" >/dev/null
set -e
if [ -e "$GIT_APP/pion.lock" ]; then
  echo "FAIL: pionc lint --fix created pion.lock!" >&2
  exit 1
fi
set +e
"$PIONC" lint --json "$GIT_APP" >/dev/null
set -e
if [ -e "$GIT_APP/pion.lock" ]; then
  echo "FAIL: pionc lint created pion.lock!" >&2
  exit 1
fi

# Nested manifest ownership transition + deterministic lock-synchronized
# concurrent ownership change during `pionc lint --fix`.
# (a) Two-state ownership comparison: without `outer/src/pion.toml` -> L_UNUSED_MUT + 1 edit;
#     with `outer/src/pion.toml` added (zero source or `.pion` list change) -> ok:true, diagnostics:[].
NEST_SYNC_PKG="$TMP_DIR/nest_sync_pkg"
mkdir -p "$NEST_SYNC_PKG/src"
wf > "$NEST_SYNC_PKG/pion.toml" <<'EOF'
[package]
name = "nest_sync_pkg"
version = "0.1.0"
EOF
wf > "$NEST_SYNC_PKG/lib.pion" <<'EOF'
pub fn call_f() -> Int {
  1
}
EOF
wf > "$NEST_SYNC_PKG/src/f.pion" <<'EOF'
pub fn nested_f() -> Int {
  let mut x = 1
  x
}
EOF
set +e
NEST_BEFORE_OUT="$("$PIONC" lint --json "$NEST_SYNC_PKG")"
NEST_BEFORE_RC=$?
set -e
[ "$NEST_BEFORE_RC" -eq 1 ] || { echo "FAIL: expected L_UNUSED_MUT before src/pion.toml: $NEST_BEFORE_OUT" >&2; exit 1; }
printf '%s' "$NEST_BEFORE_OUT" | grep -q '"code":"L_UNUSED_MUT"' || { echo "FAIL: missing L_UNUSED_MUT: $NEST_BEFORE_OUT" >&2; exit 1; }
printf '%s' "$NEST_BEFORE_OUT" | grep -q '"edits":\[{' || { echo "FAIL: missing edit before src/pion.toml: $NEST_BEFORE_OUT" >&2; exit 1; }

wf > "$NEST_SYNC_PKG/src/pion.toml" <<'EOF'
[package]
name = "nested_sub"
version = "0.1.0"
EOF
NEST_AFTER_OUT="$("$PIONC" lint --json "$NEST_SYNC_PKG")"
[ "$NEST_AFTER_OUT" = '{"ok":true,"diagnostics":[]}' ] || { echo "FAIL: expected clean outer lint after src/pion.toml: $NEST_AFTER_OUT" >&2; exit 1; }
rm -f "$NEST_SYNC_PKG/src/pion.toml"

# (b) Deterministic lock-synchronized concurrent `src/pion.toml` creation (zero sleep race):
#     hold LOCK_EX on an isolated `PION_CACHE_DIR/lint-fix.lock`, wait until `pionc` opens
#     `lint-fix.lock` (meaning all eval rounds & final_ev finished and it is blocked on flock),
#     then create `src/pion.toml` (leaving `.pion` files untouched) and release LOCK_EX.
NEST_LOCK_CACHE="$TMP_DIR/nest_lock_cache"
mkdir -p "$NEST_LOCK_CACHE"
python3 -S - "$PIONC" "$NEST_SYNC_PKG" "$NEST_LOCK_CACHE" <<'PYEOF'
import fcntl, json, os, subprocess, sys, time

pionc, pkg_dir, cache_dir = sys.argv[1], sys.argv[2], sys.argv[3]
lock_path = os.path.join(cache_dir, "lint-fix.lock")
src_f = os.path.join(pkg_dir, "src", "f.pion")
orig_f = open(src_f, "r", encoding="utf-8").read()

def proc_has_lock_open(pid, target_path):
    real_target = os.path.realpath(target_path)
    fd_dir = f"/proc/{pid}/fd"
    if os.path.isdir(fd_dir):
        try:
            for name in os.listdir(fd_dir):
                try:
                    if os.path.realpath(os.readlink(os.path.join(fd_dir, name))) == real_target:
                        return True
                except OSError:
                    pass
        except OSError:
            pass
        return False
    # macOS fallback via lsof
    try:
        res = subprocess.run(
            ["lsof", "-Fn", "-p", str(pid)],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        )
        return os.path.basename(target_path) in res.stdout
    except Exception:
        return False

lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
proc = None
try:
    fcntl.flock(lock_fd, fcntl.LOCK_EX)
    env = os.environ.copy()
    env["PION_CACHE_DIR"] = cache_dir
    proc = subprocess.Popen(
        [pionc, "lint", "--fix", "--json", pkg_dir],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    deadline = time.monotonic() + 30.0
    opened = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate()
            raise AssertionError(f"pionc exited early before waiting on lock: rc={proc.returncode} out={out} err={err}")
        if proc_has_lock_open(proc.pid, lock_path):
            opened = True
            break
        time.sleep(0.01)
    assert opened, "timed out waiting for pionc to block on lint-fix.lock"

    # Mutate ONLY ownership by creating nested `src/pion.toml` (zero `.pion` changes).
    with open(os.path.join(pkg_dir, "src", "pion.toml"), "w", encoding="utf-8") as mf:
        mf.write('[package]\nname = "nested_sub"\nversion = "0.1.0"\n')

    fcntl.flock(lock_fd, fcntl.LOCK_UN)
    out, err = proc.communicate(timeout=30)
    assert proc.returncode == 1, f"expected exit 1 on concurrent ownership change, got {proc.returncode}: out={out} err={err}"
    d = json.loads(out)
    assert d.get("ok") is False, f"expected ok:false, got {d}"
    assert d.get("fixed") == 0, f"expected fixed:0, got {d}"
    assert d.get("files") == [], f"expected files:[], got {d}"
    assert d.get("diagnostics") == [], f"expected diagnostics:[], got {d}"
    assert isinstance(d.get("error"), str) and len(d["error"]) > 0, f"expected non-empty error, got {d}"
    after_f = open(src_f, "r", encoding="utf-8").read()
    assert after_f == orig_f, f"src/f.pion was modified despite concurrent ownership change!\nBEFORE:\n{orig_f}\nAFTER:\n{after_f}"

    # (c) Concurrent subdirectory creation inside flat `src/` during `lint --fix` must abort.
    os.remove(os.path.join(pkg_dir, "src", "pion.toml"))
    fcntl.flock(lock_fd, fcntl.LOCK_EX)
    proc = subprocess.Popen(
        [pionc, "lint", "--fix", "--json", pkg_dir],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    deadline = time.monotonic() + 30.0
    opened = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate()
            raise AssertionError(f"pionc exited early before waiting on lock (c): rc={proc.returncode} out={out} err={err}")
        if proc_has_lock_open(proc.pid, lock_path):
            opened = True
            break
        time.sleep(0.01)
    assert opened, "timed out waiting for pionc to block on lint-fix.lock (c)"
    sub_added = os.path.join(pkg_dir, "src", "added_sub")
    os.mkdir(sub_added)
    with open(os.path.join(sub_added, "extra.pion"), "w", encoding="utf-8") as ef:
        ef.write("pub fn extra() -> Int { 2 }\n")
    fcntl.flock(lock_fd, fcntl.LOCK_UN)
    out, err = proc.communicate(timeout=30)
    assert proc.returncode == 1, f"expected exit 1 on concurrent src/added_sub creation, got {proc.returncode}: out={out} err={err}"
    d = json.loads(out)
    assert d.get("ok") is False and d.get("fixed") == 0 and d.get("files") == [], f"unexpected concurrent subdir result: {d}"
    assert "directory contents changed" in d.get("error", ""), f"unexpected error: {d}"
    assert open(src_f, "r", encoding="utf-8").read() == orig_f, "source file mutated after concurrent src/added_sub"
finally:
    if proc is not None and proc.poll() is None:
        proc.kill()
        proc.wait()
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
    except OSError:
        pass
    os.close(lock_fd)
PYEOF

# 11b. L_RC_CLOSURE_CYCLE: reports exact cycle on multiline push & Ref cell, 0 false positives on shadowing,
#      and --fix leaves the file untouched (no machine edit).
RC_DIR="$TMP_DIR/rc_cycle_pkg"
mkdir -p "$RC_DIR/src"
wf > "$RC_DIR/pion.toml" <<'EOF'
[package]
name = "rc_cycle_pkg"
version = "0.1.0"
EOF
wf > "$RC_DIR/src/lib.pion" <<'EOF'
struct Cell[T] {
  mut v : T
}

pub fn leaky_and_clean() -> Int {
  let step : Array[() -> Unit] = []
  step.push(
    fn() -> Unit {
      let _ = step.length()
    },
  )
  let c = Cell::{ v: fn() -> Unit { () } }
  c.v = fn() -> Unit { (c.v)() }
  let clean : Array[() -> Unit] = []
  clean.push(fn() -> Unit {
    let clean = [1]
    let _ = clean.length()
  })
  step.length() + clean.length()
}
EOF
RC_HASH_BEFORE="$(file_sha256 "$RC_DIR/src/lib.pion")"
set +e
RC_LINT_OUT="$("$PIONC" lint --json "$RC_DIR")"
RC_LINT_RC=$?
RC_FIX_OUT="$("$PIONC" lint --fix --json "$RC_DIR")"
RC_FIX_RC=$?
set -e
[ "$RC_LINT_RC" -eq 1 ] || { echo "FAIL: expected rc=1 for L_RC_CLOSURE_CYCLE, got $RC_LINT_RC: $RC_LINT_OUT" >&2; exit 1; }
[ "$RC_FIX_RC" -eq 1 ] || { echo "FAIL: expected --fix rc=1 with remaining L_RC_CLOSURE_CYCLE, got $RC_FIX_RC: $RC_FIX_OUT" >&2; exit 1; }
RC_HASH_AFTER="$(file_sha256 "$RC_DIR/src/lib.pion")"
[ "$RC_HASH_BEFORE" = "$RC_HASH_AFTER" ] || { echo "FAIL: --fix must not modify file for non-fixable L_RC_CLOSURE_CYCLE!" >&2; exit 1; }
python3 -S - "$RC_LINT_OUT" "$RC_FIX_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
f = json.loads(sys.argv[2])
rc_diags = [x for x in d["diagnostics"] if x["code"] == "L_RC_CLOSURE_CYCLE"]
assert len(rc_diags) == 2, f"expected exactly 2 L_RC_CLOSURE_CYCLE diagnostics, got: {d}"
assert all(len(x.get("edits", [])) == 0 for x in rc_diags), f"unexpected edits on L_RC_CLOSURE_CYCLE: {rc_diags}"
assert f["fixed"] == 0 and f["files"] == [], f"expected 0 --fix writes, got: {f}"
PYEOF

# 12. Real examples/ packages lint clean, and strict dynamic dogfood check explicitly
#     including all `compiler/src/core/*.pion` (including `lint*_test.pion`) together with
#     `compiler/src/cli/*.pion` (one compilation unit with core; step 13 reuses the JSON).
for EX in examples/text_stats examples/http_loopback; do
  EX_OUT="$("$PIONC" lint --json "$ROOT_DIR/$EX")"
  [ "$EX_OUT" = '{"ok":true,"diagnostics":[]}' ] || { echo "FAIL: pionc lint $EX -> $EX_OUT" >&2; exit 1; }
done
set +e
CORE_LINT_OUT="$("$PIONC" lint --json "$ROOT_DIR/compiler/src/core"/*.pion "$ROOT_DIR/compiler/src/cli"/*.pion)"
CORE_LINT_RC=$?
set -e
if [ "$CORE_LINT_RC" -ne 0 ] && [ "$CORE_LINT_RC" -ne 1 ]; then
  echo "FAIL: unexpected exit code $CORE_LINT_RC from core dogfood lint" >&2
  exit 1
fi
# Pass the dogfood JSON through a file: it can exceed the per-argument limit (128 KiB on Linux).
printf '%s' "$CORE_LINT_OUT" > "$TMP_DIR/core_lint.json"
python3 -S - "$TMP_DIR/core_lint.json" "$ROOT_DIR/compiler/src/core" "$CORE_LINT_RC" <<'PYEOF'
import glob, json, os, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
rc = int(sys.argv[3])
assert "error" not in d, f"unexpected error field in core dogfood JSON: {d}"
assert isinstance(d.get("ok"), bool), f"missing/non-bool ok in core dogfood JSON: {d}"
assert isinstance(d.get("diagnostics"), list), f"missing diagnostics array in core dogfood JSON: {d}"
diags = d["diagnostics"]
if rc == 0:
    assert d["ok"] is True and len(diags) == 0, f"rc=0 mismatch: {d}"
else:
    assert rc == 1 and d["ok"] is False and len(diags) > 0, f"rc={rc} mismatch: {d}"
e_diags = [x for x in diags if str(x.get("code", "")).startswith("E_")]
if e_diags:
    print("FAIL: unexpected E_* diagnostics in core/*.pion dogfood:", e_diags, file=sys.stderr)
    sys.exit(1)
lint_files = {os.path.basename(p) for p in glob.glob(os.path.join(sys.argv[2], "lint*.pion"))}
assert len(lint_files) >= 2 and "lint.pion" in lint_files and "lint_test.pion" in lint_files, f"expected lint*.pion files, got {lint_files}"
bad = [x for x in diags if os.path.basename(x.get("file", "")) in lint_files]
if bad:
    print("FAIL: dogfood diagnostics on lint*.pion:", bad, file=sys.stderr)
    sys.exit(1)
PYEOF

# 13. Release-stripped side effects stay out of the tree: `--release` removes
#     `debug_assert`, so a side effect inside one (`L_DEBUG_ASSERT_SIDE_EFFECT`) silently
#     changes what release builds and release-mode tests do. Every package under std/ (nested E2E apps and tests
#     included) and compiler/src/{core,cli} (step 12's JSON) must report 0 hits, and a
#     fixture checks both World IO and mutation of a caller-owned variable.
DA_NEG="$TMP_DIR/da_neg"
mkdir -p "$DA_NEG/src"
wf > "$DA_NEG/pion.toml" <<'EOF'
[package]
name = "da_neg"
version = "0.1.0"
EOF
wf > "$DA_NEG/src/lib.pion" <<'EOF'
pub fn answer() -> Int {
  42
}

pub fn bump(mut n : Int) -> Bool {
  n += 1
  true
}
EOF
wf > "$DA_NEG/src/lib_test.pion" <<'EOF'
test "injected release-stripped side effects" (w : World) {
  debug_assert(answer() == 42, "pure check stays allowed")
  debug_assert(fs_write(w, "/nonexistent-dir/da_neg", "x").is_ok(), "write skipped by --release")
  let mut n = 0
  debug_assert(bump(mut n), "mutation skipped by --release")
}
EOF
python3 -S - "$PIONC" "$ROOT_DIR" "$TMP_DIR/core_lint.json" "$CORE_LINT_RC" "$DA_NEG" <<'PYEOF'
import concurrent.futures, glob, json, os, subprocess, sys
pionc, root, core_json, core_rc, neg = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5]
CODE = "L_DEBUG_ASSERT_SIDE_EFFECT"
NEW_RULES = {
    "L_BOOL_COMPARISON", "L_DOUBLE_NEGATION", "L_REDUNDANT_IF_BOOL",
    "L_EMPTY_ELSE", "L_IDENTICAL_BRANCHES", "L_SELF_COMPARISON",
    "L_MATCH_IS_PREDICATE", "L_MANUAL_TRY", "L_MANUAL_UNWRAP_OR",
    "L_REDUNDANT_TO_STRING", "L_SB_TO_STRING_LENGTH", "L_SB_WRITE_ALLOC",
    "L_SLICE_EQ_ALLOC", "L_PUSH_LOOP_EXTEND", "L_INDEX_OF_CONTAINS",
    "L_MAP_CONTAINS_THEN_GET", "L_RAW_HEX_PUSH", "L_MAP_GET_IS_SOME",
    "L_TO_BYTES_ALLOC", "L_IF_ELSE_LITERAL_CHAIN", "L_DUP_LITERAL_PREDICATE",
    "L_MANUAL_SEARCH_LOOP",
}

def load_diags(label, rc, text):
    if rc not in (0, 1):
        sys.exit(f"FAIL: pionc lint {label} exited {rc}: {text[:2000]}")
    try:
        d = json.loads(text)
    except ValueError as e:
        sys.exit(f"FAIL: pionc lint {label} printed non-JSON ({e}): {text[:2000]}")
    diags = d.get("diagnostics")
    if not isinstance(diags, list):
        sys.exit(f"FAIL: pionc lint {label}: no diagnostics array: {text[:2000]}")
    errs = [x for x in diags if str(x.get("code", "")).startswith("E_")]
    if errs:
        # E_* stops lint before its rules run, so 0 hits would prove nothing.
        sys.exit(f"FAIL: pionc lint {label} reported E_* (rules did not run): {errs[:5]}")
    return diags

def lint(args):
    path, offline = args
    env = os.environ.copy()
    cmd = [pionc, "lint", "--json"]
    if offline:
        env["PION_SRC"] = root
        cmd.append("--offline")
    cmd.append(path)
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    return path, p.returncode, p.stdout + p.stderr

pkgs = sorted(os.path.dirname(t) for t in glob.glob(os.path.join(root, "std", "**", "pion.toml"), recursive=True))
if len(pkgs) < 10 or os.path.join(root, "std", "fs", "e2e", "app") not in pkgs:
    sys.exit(f"FAIL: expected std packages including nested E2E apps, got {pkgs}")
# Exclude examples and benchmarks requiring external git dependencies unavailable in cold offline CI caches.
GIT_OFFLINE_SKIP = {
    "examples/cli-guide",
    "examples/relman",
    "examples/relman-min",
    "examples/relman/packages/relcore",
    "benchmarks/cli_rosetta/pion_argp",
    "benchmarks/cli_rosetta/pion_lex",
    "benchmarks/cli_rosetta/pion_small",
    "benchmarks/cli_rosetta/ref/pion_args",
}
extra_pkgs = (
    sorted(
        d for t in glob.glob(os.path.join(root, "examples", "**", "pion.toml"), recursive=True)
        for d in (os.path.dirname(t),)
        if os.path.relpath(d, root).replace(os.sep, "/") not in GIT_OFFLINE_SKIP
    )
    + sorted(
        d for t in glob.glob(os.path.join(root, "benchmarks", "**", "pion.toml"), recursive=True)
        for d in (os.path.dirname(t),)
        if "agent_eval/errors/" not in t.replace(os.sep, "/")
        and os.path.relpath(d, root).replace(os.sep, "/") not in GIT_OFFLINE_SKIP
    )
    + sorted(glob.glob(os.path.join(root, "benchmarks", "pion", "*.pion")))
    + sorted(glob.glob(os.path.join(root, "benchmarks", "v2", "pion", "*.pion")))
    + [os.path.join(root, p) for p in ("site", "tools/qbe_tv", "tools/qbe_tv_cli")]
)
jobs = [(p, False) for p in pkgs] + [(p, True) for p in extra_pkgs] + [(neg, False)]
with concurrent.futures.ThreadPoolExecutor(max_workers=min(os.cpu_count() or 1, 8)) as ex:
    results = list(ex.map(lint, jobs))
neg_res = results.pop()
extra_res = results[len(pkgs):]
std_res = results[:len(pkgs)]
with open(core_json) as f:
    core_res = ("compiler/src/{core,cli}", core_rc, f.read())

found = []
new_found = []
for label, rc, text in std_res:
    rel = os.path.relpath(label, root) if label.startswith(root) else label
    ds = load_diags(rel, rc, text)
    found += [x for x in ds if x.get("code") == CODE]
    new_found += [x for x in ds if x.get("code") in NEW_RULES]
# compiler/src/{core,cli}: enforce 0 hits on all production and test sources.
core_ds = load_diags(core_res[0], core_res[1], core_res[2])
found += [x for x in core_ds if x.get("code") == CODE]
new_found += [x for x in core_ds if x.get("code") in NEW_RULES]
for label, rc, text in extra_res:
    rel = os.path.relpath(label, root) if label.startswith(root) else label
    ds = load_diags(rel, rc, text)
    new_found += [x for x in ds if x.get("code") in NEW_RULES]

if found:
    for x in found:
        print(f"FAIL: {CODE} {os.path.relpath(x.get('file', ''), root)}:{x.get('line')}: {x.get('message', '')}", file=sys.stderr)
    sys.exit(f"FAIL: {len(found)} {CODE} hit(s) in std/* or compiler/src: bind the side effect with `let` before the debug_assert")
if new_found:
    for x in new_found:
        print(f"FAIL: {x.get('code')} {os.path.relpath(x.get('file', ''), root)}:{x.get('line')}: {x.get('message', '')}", file=sys.stderr)
    sys.exit(f"FAIL: {len(new_found)} new-rule hit(s) in std/*, examples/*, benchmarks/*, site, tools/qbe_tv*, or compiler/src")
neg_lines = sorted(x.get("line") for x in load_diags("da_neg", neg_res[1], neg_res[2]) if x.get("code") == CODE)
if neg_res[1] != 1 or neg_lines != [3, 5]:
    sys.exit(f"FAIL: expected {CODE} on da_neg lib_test.pion lines 3 and 5, got {neg_lines} (rc={neg_res[1]}): {neg_res[2][:2000]}")
print(f"[PASS] {CODE}: 0 hits in {len(pkgs)} std packages + compiler/src/{{core,cli}}; 0 hits across {len(NEW_RULES)} new rules in {len(pkgs) + len(extra_pkgs) + 1} targets; injected write and mutation caught")
PYEOF

# 13b. The same rule follows dependency bodies. A warm cache gives lint `.pionstub`s
#      without bodies and a cold one full bodies: both must report the same lines,
#      through one and two packages, with two packages of one name told apart, under
#      `--workspace` too, and never for read-only calls. `net` is
#      the real std/net.
DA_X="$TMP_DIR/da_cross"
mkdir -p "$DA_X/disk" "$DA_X/v1/util" "$DA_X/v2/util" "$DA_X/store" "$DA_X/app"
wf > "$DA_X/pion.toml" <<'EOF'
[workspace]
members = ["disk", "store", "app"]
EOF
wf > "$DA_X/disk/pion.toml" <<'EOF'
[package]
name = "disk"
version = "0.1.0"
EOF
wf > "$DA_X/disk/lib.pion" <<'EOF'
pub fn put(w : World, path : String) -> Result[Unit, String] {
  fs_write(w, path, "x")
}

pub fn has(w : World, path : String) -> Bool {
  fs_exists(w, path)
}

pub fn a() -> Int { 1 }

pub fn b() -> Int { 2 }
EOF
for v in v1 v2; do
  wf > "$DA_X/$v/util/pion.toml" <<EOF
[package]
name = "util"
version = "$([ $v = v1 ] && echo 1.0.0 || echo 2.0.0)"
EOF
done
wf > "$DA_X/v1/util/lib.pion" <<'EOF'
pub fn touch(w : World, path : String) -> Bool {
  fs_exists(w, path)
}

pub fn a() -> Int { 1 }

pub fn b() -> Int { 2 }

pub fn c() -> Int { 3 }
EOF
wf > "$DA_X/v2/util/lib.pion" <<'EOF'
pub fn touch(w : World, path : String) -> Bool {
  fs_write(w, path, "").is_ok()
}

pub fn a() -> Int { 1 }

pub fn b() -> Int { 2 }

pub fn c() -> Int { 3 }
EOF
wf > "$DA_X/store/pion.toml" <<'EOF'
[package]
name = "store"
version = "0.1.0"

[dependencies]
disk = { path = "../disk" }
fs = { std = true }
EOF
wf > "$DA_X/store/lib.pion" <<'EOF'
import "disk"
import "fs"

pub struct Store {
  dir : String
}

pub fn open(dir : String) -> Store {
  Store::{ dir }
}

fn id_path(dir : String) -> String {
  dir + "/id"
}

pub fn Store::save_identity(self : Store, w : World) -> Result[Unit, String] {
  disk::put(w, id_path(self.dir))
}

pub fn Store::has_identity(self : Store, w : World) -> Bool {
  disk::has(w, id_path(self.dir))
}

pub fn Store::drop_identity(self : Store, w : World) -> Bool {
  fs::remove_file(w, id_path(self.dir)).is_ok()
}

pub fn Store::load_identity(self : Store, w : World) -> Bool {
  match fs::open_read(w, id_path(self.dir)) {
    Ok(f) => {
      let got = fs::read(w, f, 16).is_ok()
      let _ = fs::close(w, f)
      got
    }
    Err(_) => false
  }
}
EOF
wf > "$DA_X/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
disk = { path = "../disk" }
store = { path = "../store" }
old = { path = "../v1/util", package = "util" }
new = { path = "../v2/util", package = "util" }
net = { std = true }
EOF
wf > "$DA_X/app/lib.pion" <<'EOF'
import "disk"
import "new"
import "old"
import "store"

pub fn answer(w : World) -> Bool {
  disk::has(w, ".") && new::a() == old::a() && store::open(".").has_identity(w)
}
EOF
wf > "$DA_X/app/lib_test.pion" <<'EOF'
import "disk"
import "net"
import "new"
import "old"
import "store"

test "identity" (w : World) {
  let s = store::open("/nonexistent-dir")
  debug_assert(disk::put(w, "/nonexistent-dir/a").is_ok(), "one package away")
  debug_assert(s.save_identity(w).is_ok(), "two packages away")
  debug_assert(new::touch(w, "/nonexistent-dir/b"), "writes in version 2")
  debug_assert(s.drop_identity(w), "a standard library write")
  debug_assert(old::touch(w, "/nonexistent-dir/b"), "reads in version 1")
  debug_assert(disk::has(w, "/nonexistent-dir/a"))
  debug_assert(s.has_identity(w))
  debug_assert(s.load_identity(w), "opens, reads and closes its own handle")
}

test "poller" (w : World) {
  match net::poller_new(w) {
    Ok(p) => {
      debug_assert(net::poller_add(w, p, 1, net::EV_READ), "watches a descriptor")
      debug_assert(net::poller_mod(w, p, 1, net::EV_WRITE), "changes what it watches for")
      debug_assert(net::poller_del(w, p, 1), "stops watching it")
      debug_assert(net::poller_wait(w, p, 0) >= 0, "takes the events that are ready")
      debug_assert(!net::poller_is_closed(p), "reads a flag")
      debug_assert(net::last_os_error(w) == 0, "reads the last error")
      net::poller_close(w, p)
    }
    Err(_) => ()
  }
}
EOF
mkdir -p "$TMP_DIR/da_cross_cache"
e2e_seed_ccver "$TMP_DIR/da_cross_cache"
python3 -S - "$PIONC" "$DA_X" "$TMP_DIR/da_cross_cache" <<'PYEOF'
import json, os, subprocess, sys
pionc, root, cache = sys.argv[1:]
env = dict(os.environ, PION_CACHE_DIR=cache)
for label, args in [("cold", ["app"]), ("warm", ["app"]), ("workspace", ["--workspace", "."])]:
    p = subprocess.run([pionc, "lint", "--json", *args], cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        diags = json.loads(p.stdout).get("diagnostics", [])
    except ValueError:
        sys.exit(f"FAIL: da_cross {label}: non-JSON output (rc={p.returncode}): {p.stdout[:2000]}{p.stderr[:2000]}")
    got = sorted((os.path.basename(x.get("file", "")), x.get("line"), x.get("code")) for x in diags)
    want = [("lib_test.pion", n, "L_DEBUG_ASSERT_SIDE_EFFECT") for n in (9, 10, 11, 12, 22, 23, 24, 25)]
    if p.returncode != 1 or got != want:
        sys.exit(f"FAIL: da_cross {label}: expected {want}, got {got} (rc={p.returncode}): {p.stdout[:2000]}{p.stderr[:2000]}")
print("[PASS] L_DEBUG_ASSERT_SIDE_EFFECT follows dependency bodies: cold, warm and --workspace agree")
PYEOF

# Cross-target `#derive` provider safety when only dependencies declare `[targets]`:
# 1) Counterexample 1: deleting `import "b"` (wasm32-only Show provider) would break wasm32.
DERIVE_DEL="$TMP_DIR/derive_targets_del"
mkdir -p "$DERIVE_DEL/a" "$DERIVE_DEL/b" "$DERIVE_DEL/app"
cat > "$DERIVE_DEL/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"

[targets]
"native.pion" = ["native"]
"wasm.pion" = ["wasm32"]
EOF
cat > "$DERIVE_DEL/a/native.pion" <<'EOF'
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}

impl Show for Int {
  fn show(self : Int, sb : StringBuilder) -> Unit {
    sb.write_string(self.to_string())
  }
}
EOF
cat > "$DERIVE_DEL/a/wasm.pion" <<'EOF'
pub fn a_wasm() -> Int {
  0
}
EOF
cat > "$DERIVE_DEL/b/pion.toml" <<'EOF'
[package]
name = "b"
version = "0.1.0"

[targets]
"native.pion" = ["native"]
"wasm.pion" = ["wasm32"]
EOF
cat > "$DERIVE_DEL/b/native.pion" <<'EOF'
pub fn b_native() -> Int {
  0
}
EOF
cat > "$DERIVE_DEL/b/wasm.pion" <<'EOF'
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}

impl Show for Int {
  fn show(self : Int, sb : StringBuilder) -> Unit {
    sb.write_string(self.to_string())
  }
}
EOF
cat > "$DERIVE_DEL/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
a = { path = "../a" }
b = { path = "../b" }
EOF
cat > "$DERIVE_DEL/app/lib.pion" <<'EOF'
import "a"
import "b"

#derive(Show)
pub struct Box {
  v : Int
}
EOF
set +e
DD_OUT=$("$PIONC" lint --fix --json "$DERIVE_DEL/app")
DD_RC=$?
set -e
[ "$DD_RC" -eq 1 ] || fail "derive_targets_del: expected lint --fix rc 1, got $DD_RC: $DD_OUT"
python3 -S - "$DD_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
if d.get("fixed") != 0:
    sys.exit(f"FAIL: derive_targets_del expected fixed==0, got {d}")
unused = [x for x in d.get("diagnostics", []) if x.get("code") == "L_UNUSED_IMPORT"]
if len(unused) != 1 or unused[0].get("edits"):
    sys.exit(f"FAIL: derive_targets_del expected unfixed L_UNUSED_IMPORT for b, got {d}")
PYEOF
grep -q 'import "b"' "$DERIVE_DEL/app/lib.pion" || fail "derive_targets_del: import \"b\" was deleted"
"$PIONC" check --target wasm32 "$DERIVE_DEL/app" >/dev/null || fail "derive_targets_del: wasm32 check failed"

# 2) Counterexample 2: inserting `import "c"` (wasm32-only Show provider) into a file
#    with unconditional Show provider `f` would trigger E_DERIVE_AMBIGUOUS_PROVIDER on wasm32.
DERIVE_INS="$TMP_DIR/derive_targets_ins"
mkdir -p "$DERIVE_INS/f" "$DERIVE_INS/c" "$DERIVE_INS/app"
cat > "$DERIVE_INS/f/pion.toml" <<'EOF'
[package]
name = "f"
version = "0.1.0"
EOF
cat > "$DERIVE_INS/f/lib.pion" <<'EOF'
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}

impl Show for Int {
  fn show(self : Int, sb : StringBuilder) -> Unit {
    sb.write_string(self.to_string())
  }
}
EOF
cat > "$DERIVE_INS/c/pion.toml" <<'EOF'
[package]
name = "c"
version = "0.1.0"

[targets]
"native.pion" = ["native"]
"wasm.pion" = ["wasm32"]
EOF
cat > "$DERIVE_INS/c/native.pion" <<'EOF'
pub fn num() -> Int {
  1
}
EOF
cat > "$DERIVE_INS/c/wasm.pion" <<'EOF'
pub fn num() -> Int {
  1
}

pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}

impl Show for Int {
  fn show(self : Int, sb : StringBuilder) -> Unit {
    sb.write_string(self.to_string())
  }
}
EOF
cat > "$DERIVE_INS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
f = { path = "../f" }
c = { path = "../c" }
EOF
cat > "$DERIVE_INS/app/a.pion" <<'EOF'
import "f"

#derive(Show)
pub struct Box {
  v : Int
}

pub fn run() -> Int {
  c::num()
}
EOF
cat > "$DERIVE_INS/app/b.pion" <<'EOF'
import "c"

pub fn keep() -> Int {
  c::num()
}
EOF
set +e
DI_OUT=$("$PIONC" lint --fix --json "$DERIVE_INS/app")
DI_RC=$?
set -e
[ "$DI_RC" -eq 1 ] || fail "derive_targets_ins: expected lint --fix rc 1, got $DI_RC: $DI_OUT"
python3 -S - "$DI_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
if d.get("fixed") != 0:
    sys.exit(f"FAIL: derive_targets_ins expected fixed==0, got {d}")
imp = [x for x in d.get("diagnostics", []) if x.get("code") == "L_IMPLICIT_IMPORT"]
if len(imp) != 1 or imp[0].get("edits"):
    sys.exit(f"FAIL: derive_targets_ins expected unfixed L_IMPLICIT_IMPORT for c, got {d}")
PYEOF
if grep -q 'import "c"' "$DERIVE_INS/app/a.pion"; then
  fail "derive_targets_ins: import \"c\" was inserted into a.pion"
fi
"$PIONC" check --target wasm32 "$DERIVE_INS/app" >/dev/null || fail "derive_targets_ins: wasm32 check failed"

# 3) Positive case: `[targets]` dep `d` has no derive provider traits (like std/os),
#    so a `#derive(Show)` file still auto-inserts implicit `import "d"` and removes
#    another unused `import "d"`.
DERIVE_POS="$TMP_DIR/derive_targets_pos"
mkdir -p "$DERIVE_POS/f" "$DERIVE_POS/d" "$DERIVE_POS/app"
cat > "$DERIVE_POS/f/pion.toml" <<'EOF'
[package]
name = "f"
version = "0.1.0"
EOF
cat > "$DERIVE_POS/f/lib.pion" <<'EOF'
pub trait Show {
  show(self : Self, sb : StringBuilder) -> Unit
}

impl Show for Int {
  fn show(self : Int, sb : StringBuilder) -> Unit {
    sb.write_string(self.to_string())
  }
}
EOF
cat > "$DERIVE_POS/d/pion.toml" <<'EOF'
[package]
name = "d"
version = "0.1.0"

[targets]
"native.pion" = ["native"]
"wasm.pion" = ["wasm32"]
EOF
cat > "$DERIVE_POS/d/native.pion" <<'EOF'
pub fn num() -> Int {
  1
}
EOF
cat > "$DERIVE_POS/d/wasm.pion" <<'EOF'
pub fn num() -> Int {
  1
}
EOF
cat > "$DERIVE_POS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
f = { path = "../f" }
d = { path = "../d" }
EOF
cat > "$DERIVE_POS/app/a.pion" <<'EOF'
import "f"

#derive(Show)
pub struct Box {
  v : Int
}

pub fn run() -> Int {
  d::num()
}
EOF
cat > "$DERIVE_POS/app/b.pion" <<'EOF'
import "d"

pub fn keep() -> Int {
  0
}
EOF
DP_OUT=$("$PIONC" lint --fix --json "$DERIVE_POS/app") || fail "derive_targets_pos: lint --fix failed: $DP_OUT"
python3 -S - "$DP_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
if not d.get("ok") or d.get("fixed", 0) != 2:
    sys.exit(f"FAIL: derive_targets_pos expected ok=true fixed=2, got {d}")
PYEOF
grep -q 'import "d"' "$DERIVE_POS/app/a.pion" || fail "derive_targets_pos: expected import \"d\" inserted in a.pion"
if grep -q 'import "d"' "$DERIVE_POS/app/b.pion"; then
  fail "derive_targets_pos: expected unused import \"d\" removed from b.pion"
fi
"$PIONC" check "$DERIVE_POS/app" >/dev/null || fail "derive_targets_pos: native check failed"
"$PIONC" check --target wasm32 "$DERIVE_POS/app" >/dev/null || fail "derive_targets_pos: wasm32 check failed"

# Antifootgun rules: L_REMOVE_FRONT_IN_LOOP, L_LOOP_TRANSIENT_BUFFER, L_SILENT_TRY_DISCARD
AF_POS="$TMP_DIR/af_w23_pos"
AF_NEG="$TMP_DIR/af_w23_neg"
mkdir -p "$AF_POS" "$AF_NEG"
cat > "$AF_POS/pion.toml" <<'EOF'
[package]
name = "af_w23_pos"
version = "0.1.0"
EOF
cat > "$AF_POS/main.pion" <<'EOF'
pub fn drain(xs : Array[Int]) -> Int {
  let mut sum = 0
  while xs.length() > 0 {
    sum += xs.remove(0)
  }
  sum
}

pub fn transient(xs : Array[String]) -> Int {
  let mut total = 0
  for x in xs {
    let sb = StringBuilder()
    sb.write_string(x)
    total += sb.to_string().length()
  }
  total
}

pub fn swallow(r : Result[Int, String]) -> Unit {
  match r {
    Ok(_) => ()
    Err(_) => ()
  }
}
EOF
AF_POS_OUT=$("$PIONC" lint --json "$AF_POS") || true
python3 -S - "$AF_POS_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
codes = {x["code"] for x in d.get("diagnostics", [])}
want = {"L_REMOVE_FRONT_IN_LOOP", "L_LOOP_TRANSIENT_BUFFER", "L_SILENT_TRY_DISCARD"}
if not want.issubset(codes):
    sys.exit(f"FAIL: expected {want} in {codes}, full={d}")
PYEOF

cat > "$AF_NEG/pion.toml" <<'EOF'
[package]
name = "af_w23_neg"
version = "0.1.0"
EOF
cat > "$AF_NEG/main.pion" <<'EOF'
pub fn clean(xs : Array[Int], ys : Array[String], r : Result[Int, String], n : Int) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < xs.length() {
    if i == 2 {
      sum += xs.remove(i)
    }
    i += 1
  }
  for _ in 0..<n {
    if xs.length() > 0 {
      sum += xs.remove(0)
      break
    }
  }
  let sb = StringBuilder()
  for y in ys {
    sb.reset()
    sb.write_string(y)
    sum += sb.length()
  }
  let _ = r
  let ok_val = r.unwrap_or(0)
  sum + ok_val
}
EOF
AF_NEG_OUT=$("$PIONC" lint --json "$AF_NEG") || fail "af_w23_neg: lint failed: $AF_NEG_OUT"
python3 -S - "$AF_NEG_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
if not d.get("ok") or d.get("diagnostics"):
    sys.exit(f"FAIL: af_w23_neg expected clean lint, got {d}")
PYEOF

# 13c. A `|` pattern binding names shares one guard and body across alternatives.
#     Homogeneous bound `|` groups leave type-dependent rules (and `L_UNUSED_UNSAFE`) alone:
#     `--fix` finds nothing, leaves every byte of the file, and the native output stays.
#     Heterogeneous bound `|` groups are rejected with `E_TYPE_MISMATCH` and never rewritten.
ORB_DIR="$TMP_DIR/or_bind"
ORB_ORIG="$TMP_DIR/or_bind_orig"
mkdir -p "$ORB_DIR" "$ORB_ORIG"
wf > "$ORB_DIR/or.pion" <<'EOF'
enum Shape { Wide(Int64); Small(Int64) }
pub fn size(s : Shape) -> String {
  match s { Wide(x) | Small(x) => x.to_int().to_string() }
}
pub fn main(w : World) -> Int {
  io_println(w, size(Wide(4294967297L)))
  io_println(w, size(Small(7L)))
  0
}
EOF
wf > "$ORB_DIR/or2.pion" <<'EOF'
enum Shape { Wide(Int64); Small(Int64) }
pub fn size(s : Shape) -> String {
  match s { Small(x) | Wide(x) => x.to_int().to_string() }
}
pub fn main(w : World) -> Int {
  io_println(w, size(Wide(4294967297L)))
  io_println(w, size(Small(7L)))
  0
}
EOF
wf > "$ORB_DIR/guard2.pion" <<'EOF'
enum Shape { Wide(Int64); Small(Int64) }
pub fn pick(s : Shape) -> Bool {
  match s { Wide(x) | Small(x) if x.to_int().to_string() == "1" => true; _ => false }
}
pub fn main(w : World) -> Int {
  io_println(w, pick(Wide(4294967297L)).to_string())
  io_println(w, pick(Small(1L)).to_string())
  0
}
EOF
wf > "$ORB_DIR/unsafe_or.pion" <<'EOF'
struct R { n : Int }
unsafe fn R::read(self : R) -> Int { self.n + 1 }
enum Src { A(R); B(R) }
pub fn get(s : Src) -> Int {
  match s { A(x) | B(x) => unsafe { x.read() } }
}
pub fn get2(s : Src) -> Int {
  match s { B(x) | A(x) => unsafe { x.read() } }
}
pub fn main(w : World) -> Int {
  io_println(w, get(A(R::{ n: 40 })).to_string())
  io_println(w, get(B(R::{ n: 40 })).to_string())
  io_println(w, get2(A(R::{ n: 50 })).to_string())
  io_println(w, get2(B(R::{ n: 50 })).to_string())
  0
}
EOF
for ORB_CASE in or or2 guard2 unsafe_or; do
  ORB_FILE="$ORB_DIR/$ORB_CASE.pion"
  cp "$ORB_FILE" "$ORB_ORIG/$ORB_CASE.pion"
  ORB_BEFORE="$("$PIONC" run "$ORB_FILE")"
  ORB_OUT="$("$PIONC" lint --fix --json "$ORB_FILE")" || { echo "FAIL: $ORB_CASE lint --fix exited non-zero: $ORB_OUT" >&2; exit 1; }
  python3 -S - "$ORB_CASE" "$ORB_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[2])
if d.get("ok") is not True or d.get("fixed") != 0 or d.get("diagnostics") != []:
    sys.exit(f"FAIL: {sys.argv[1]} --fix must find nothing to fix, got {d}")
PYEOF
  cmp -s "$ORB_ORIG/$ORB_CASE.pion" "$ORB_FILE" || { echo "FAIL: $ORB_CASE source changed by --fix" >&2; exit 1; }
  ORB_AFTER="$("$PIONC" run "$ORB_FILE")"
  [ "$ORB_BEFORE" = "$ORB_AFTER" ] || { echo "FAIL: $ORB_CASE output changed after --fix ($ORB_BEFORE -> $ORB_AFTER)" >&2; exit 1; }
done
wf > "$ORB_DIR/het_or.pion" <<'EOF'
enum Shape { Wide(Int64); Small(Int) }
pub fn size(s : Shape) -> String {
  match s { Wide(x) | Small(x) => x.to_int().to_string() }
}
pub fn main(w : World) -> Int {
  io_println(w, size(Small(7)))
  0
}
EOF
cp "$ORB_DIR/het_or.pion" "$ORB_ORIG/het_or.pion"
set +e
HET_OUT="$("$PIONC" lint --fix --json "$ORB_DIR/het_or.pion")"
HET_RC=$?
set -e
[ "$HET_RC" -ne 0 ] || { echo "FAIL: het_or lint --fix unexpectedly succeeded: $HET_OUT" >&2; exit 1; }
python3 -S - "$HET_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
if d.get("ok") is not False:
    sys.exit(f"FAIL: het_or expected ok=false, got {d}")
diags = d.get("diagnostics") or []
if not any(x.get("code") == "E_TYPE_MISMATCH" and "or-pattern binding `x`" in x.get("message", "") for x in diags):
    sys.exit(f"FAIL: het_or expected E_TYPE_MISMATCH on or-pattern binding x, got {d}")
if any(x.get("code", "").startswith("L_") for x in diags):
    sys.exit(f"FAIL: het_or must not emit L_* when E_* exists, got {d}")
PYEOF
cmp -s "$ORB_ORIG/het_or.pion" "$ORB_DIR/het_or.pion" || { echo "FAIL: het_or source changed by --fix" >&2; exit 1; }

# 13d. Diagnostic-only advice keeps evaluation order and release points. In the first four functions
#     below the call in the loop header or on the left of `==`/`!=` replaces what the other side
#     reads, so `dst.extend(src)` and `s.view(a, b).eq_str(t)` would read it too early; in `short_eq`
#     the comparison sits behind `&&` next to a receiver named `lhs`. In `probe_slice_strong` the left
#     operand reads through the last `Strong` of a cell, which a `let` binding it would release before
#     `look(w)` runs, and in `probe_push_strong` a `let src` in the function's block would keep the
#     loop's source array, and its `Strong`, alive past `b.xs.clear()`. `--fix` writes nothing, the
#     rewrite the advice describes (views compared in the written order where the comparison stands,
#     `src` bound in a block in the loop's place) prints what the original prints and lints clean, and
#     the rewrites that ignore it print something else (the fixture really depends on the order, the
#     place and the release points).
EO_DIR="$TMP_DIR/eval_order"
mkdir -p "$EO_DIR"
wf > "$EO_DIR/orig.pion" <<'EOF'
struct S {
  mut xs : Array[Int]
}

fn fill(s : S) -> Array[Int] {
  s.xs = []
  [1]
}

fn by_reset() -> Int {
  let mut dst : Array[Int] = [9]
  let reset = fn() -> Array[Int] { dst = []; [1] }
  for y in reset() { dst.push(y) }
  dst.length()
}

fn by_fill() -> Int {
  let s = S::{ xs: [9] }
  for y in fill(s) { s.xs.push(y) }
  s.xs.length()
}

fn slice_eq() -> Bool {
  let mut s = "ab"
  let f = fn() -> String { s = "zz"; "z" }
  f() == s.slice(0, 1)
}

fn view_ne() -> Bool {
  let mut v : StrView = "ab".view(0, 1)
  let f = fn() -> String { v = "zz".view(0, 1); "z" }
  f() != v.to_string()
}

fn short_eq(ok : Bool) -> String {
  let mut calls = 0
  let lhs = "ab"
  let f = fn() -> String { calls = calls + 1; "b" }
  let hit = ok && (f() == lhs.slice(0, 1))
  hit.to_string() + "/" + calls.to_string()
}

fn look(w : Weak[String]) -> String {
  if w.is_alive() { "z" } else { "y" }
}

fn probe_slice_strong() -> Bool {
  let a = [Strong::new("z")]
  let w = a[0].downgrade()
  a.remove(0).get() == look(w).slice(0, 1)
}

struct Bag {
  xs : Array[Strong[Int]]
}

fn make() -> Array[Strong[Int]] {
  [Strong::new(1)]
}

fn probe_push_strong() -> Bool {
  let b = Bag::{ xs: [] }
  for x in make() { b.xs.push(x) }
  let w = b.xs[0].downgrade()
  b.xs.clear()
  w.is_alive()
}

pub fn main(w : World) -> Unit {
  io_println(w, by_reset().to_string() + ":" + by_fill().to_string() + ":" + slice_eq().to_string() + ":" + view_ne().to_string() + ":" + short_eq(false) + ":" + short_eq(true) + ":" + probe_slice_strong().to_string() + ":" + probe_push_strong().to_string())
}
EOF
EO_HASH_BEFORE="$(file_sha256 "$EO_DIR/orig.pion")"
set +e
EO_FIX="$("$PIONC" lint --fix --json "$EO_DIR/orig.pion")"
EO_FIX_RC=$?
set -e
[ "$EO_FIX_RC" -eq 1 ] || { echo "FAIL: eval-order --fix expected rc 1 (diag-only remaining), got $EO_FIX_RC: $EO_FIX" >&2; exit 1; }
[ "$EO_HASH_BEFORE" = "$(file_sha256 "$EO_DIR/orig.pion")" ] || { echo "FAIL: eval-order --fix modified orig.pion" >&2; exit 1; }
python3 -S - "$EO_FIX" "$EO_DIR" <<'PYEOF'
import json, os, sys
d, out_dir = json.loads(sys.argv[1]), sys.argv[2]
assert d.get("fixed") == 0 and d.get("files") == [], f"eval-order --fix must write nothing: {d}"
push = ("{ let src = ...; dst.extend(src) }",
        "bind `src` to a fresh local in a block (`{ let src = ...; dst.extend(src) }`) to preserve evaluation order and temporary lifetime before calling `dst.extend(src)`",
        "for x in src { dst.push(x) }")
slice_eq = ("t.as_view() == s.view(a, b)",
            "compare views directly with `t.as_view() == s.view(a, b)` to preserve evaluation order and temporary lifetime without allocating a copy",
            "t == s.slice(a, b)")
want = [
    (13, "L_PUSH_LOOP_EXTEND") + push,
    (19, "L_PUSH_LOOP_EXTEND") + push,
    (26, "L_SLICE_EQ_ALLOC") + slice_eq,
    (32, "L_SLICE_EQ_ALLOC", "t.as_view() != v",
     "compare views directly with `t.as_view() != v` to preserve evaluation order and temporary lifetime without allocating a copy",
     "t != v.to_string()"),
    (39, "L_SLICE_EQ_ALLOC") + slice_eq,
    (50, "L_SLICE_EQ_ALLOC") + slice_eq,
    (63, "L_PUSH_LOOP_EXTEND") + push,
]
got = [(x.get("line"), x.get("code"), x.get("expected"), x.get("fixit"), x.get("found")) for x in d.get("diagnostics", [])]
assert got == want, f"eval-order diagnostics mismatch:\n got {got}\nwant {want}"
assert all(not x.get("edits") for x in d["diagnostics"]), f"eval-order diagnostics must carry no edits: {d}"
with open(os.path.join(out_dir, "orig.pion"), encoding="utf-8") as f:
    src = f.read()
# (as written, as the advice says, a rewrite that ignores it: swapped, for `short_eq` bound before
# the whole statement under the receiver's own name, for the probes the left operand bound by a
# `let` first and `src` bound in the function's block)
rewrites = [
    ("  for y in reset() { dst.push(y) }\n", "  { let src = reset(); dst.extend(src) }\n", "  dst.extend(reset())\n"),
    ("  for y in fill(s) { s.xs.push(y) }\n", "  { let src = fill(s); s.xs.extend(src) }\n", "  s.xs.extend(fill(s))\n"),
    ("  f() == s.slice(0, 1)\n", "  f().as_view() == s.view(0, 1)\n", "  s.view(0, 1).eq_str(f())\n"),
    ("  f() != v.to_string()\n", "  f().as_view() != v\n", "  !v.eq_str(f())\n"),
    ("  let hit = ok && (f() == lhs.slice(0, 1))\n", "  let hit = ok && (f().as_view() == lhs.view(0, 1))\n",
     "  let lhs = f()\n  let hit = ok && lhs.view(0, 1).eq_str(lhs)\n"),
    ("  a.remove(0).get() == look(w).slice(0, 1)\n", "  a.remove(0).get().as_view() == look(w).view(0, 1)\n",
     "  { let lhs = a.remove(0).get(); look(w).view(0, 1).eq_str(lhs) }\n"),
    ("  for x in make() { b.xs.push(x) }\n", "  { let src = make(); b.xs.extend(src) }\n", "  let src = make()\n  b.xs.extend(src)\n"),
]
bound, direct = src, src
for old, keep, swap in rewrites:
    assert src.count(old) == 1, f"fixture line not found exactly once: {old!r}"
    bound, direct = bound.replace(old, keep), direct.replace(old, swap)
for name, text in (("bound.pion", bound), ("direct.pion", direct)):
    with open(os.path.join(out_dir, name), "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
PYEOF
EO_ORIG="$("$PIONC" run "$EO_DIR/orig.pion")"
EO_BOUND="$("$PIONC" run "$EO_DIR/bound.pion")"
EO_DIRECT="$("$PIONC" run "$EO_DIR/direct.pion")"
[ "$EO_ORIG" = "1:1:true:false:false/0:false/1:true:false" ] || { echo "FAIL: eval-order original output: '$EO_ORIG'" >&2; exit 1; }
[ "$EO_BOUND" = "$EO_ORIG" ] || { echo "FAIL: eval-order advice changed the output: '$EO_ORIG' vs '$EO_BOUND'" >&2; exit 1; }
[ "$EO_DIRECT" = "0:0:false:true:false/1:true/1:false:true" ] || { echo "FAIL: eval-order fixture no longer depends on the order: '$EO_DIRECT'" >&2; exit 1; }
EO_BOUND_LINT="$("$PIONC" lint --json "$EO_DIR/bound.pion")" || { echo "FAIL: eval-order advice lint exited $?: $EO_BOUND_LINT" >&2; exit 1; }
[ "$EO_BOUND_LINT" = '{"ok":true,"diagnostics":[]}' ] || { echo "FAIL: eval-order advice must lint clean: $EO_BOUND_LINT" >&2; exit 1; }

# 13e. The 0-hit sweep of step 13 passes for a rule that never runs as well: the two rules no other
#     step here drives through the CLI must fire on `pionc lint --json`.
SWEEP_HIT="$TMP_DIR/sweep_rules_hit.pion"
wf > "$SWEEP_HIT" <<'EOF'
pub fn is_store(op : String) -> Bool {
  op == "storel" || op == "storew" || op == "storeh" || op == "storeb" || op == "stores" || op == "stored"
}

pub fn emit(op : String) -> Int {
  if op == "storel" || op == "storew" || op == "storeh" || op == "storeb" || op == "stores" || op == "stored" { 1 } else { 0 }
}

pub fn has_num(xs : Array[Int], x : Int) -> Bool {
  for y in xs {
    if y == x { return true }
  }
  false
}
EOF
set +e
SWEEP_OUT="$("$PIONC" lint --json "$SWEEP_HIT")"
SWEEP_RC=$?
set -e
[ "$SWEEP_RC" -eq 1 ] || { echo "FAIL: sweep rules expected rc 1, got $SWEEP_RC: $SWEEP_OUT" >&2; exit 1; }
python3 -S - "$SWEEP_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
got = [(x.get("line"), x.get("code")) for x in d.get("diagnostics", [])]
want = [(6, "L_DUP_LITERAL_PREDICATE"), (10, "L_MANUAL_SEARCH_LOOP")]
assert got == want, f"expected {want} from pionc lint --json, got {d}"
assert all(not x.get("edits") for x in d["diagnostics"]), f"both rules are diagnostic-only: {d}"
PYEOF

# 13f. Rewrites keep where a temporary that keeps a `Strong` alive is released (`SPEC.md` §3.3):
#     at the end of its statement, before the branch runs in a plain `if` / `while` / `guard`
#     condition, while an `is` that succeeds (also in a `match` guard, on the left of `&&` or in a
#     value) keeps it until then. Each function `main` prints reads `w.is_alive()` where the
#     rewrite of `L_REDUNDANT_IF_BOOL`, `L_BOOL_COMPARISON`, `L_DOUBLE_NEGATION`,
#     `L_MAP_GET_IS_SOME` or `L_INDEX_OF_CONTAINS`, or what the advice of `L_MAP_CONTAINS_THEN_GET`
#     and `L_IDENTICAL_BRANCHES` describes, would move that point, and the last two give
#     `unwrap_or` a fallback of another type than the payload; the two `both(...)` calls that
#     `main` leaves out are left alone too, as §3.3 lets the temporary of their first argument live
#     until the second has run. `--fix` writes nothing and lint is clean, dev and `--release` print
#     the same before and after it, and the rewrites, made by hand, print something else (the
#     fixture really depends on the release points) or no longer compile.
RP_DIR="$TMP_DIR/release_points"
mkdir -p "$RP_DIR"
wf > "$RP_DIR/orig.pion" <<'EOF'
pub trait Show {
  show(self : Self) -> String
}

impl Show for Int {
  fn show(self : Int) -> String {
    self.to_string()
  }
}

fn tf(x : Bool) -> String {
  if x { "T" } else { "F" }
}

fn both(a : Bool, b : Bool) -> Bool {
  a && b
}

fn mk_map() -> (Map[Int, Strong[Int]], Weak[Int]) {
  let s = Strong::new(5)
  let w = s.downgrade()
  let m : Map[Int, Strong[Int]] = Map([])
  m.set(1, s)
  (m, w)
}

fn if_and() -> Bool {
  let xs = [Strong::new(true)]
  let w = xs[0].downgrade()
  (if xs.remove(0).get() { true } else { false }) && w.is_alive()
}

fn if_arg() -> Bool {
  let xs = [Strong::new(true)]
  let w = xs[0].downgrade()
  both(if xs.remove(0).get() { true } else { false }, w.is_alive())
}

fn eq_true() -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  if (Some(xs.remove(0).get()) is Some(_)) == true { w.is_alive() } else { false }
}

fn not_not() -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  if !!(Some(xs.remove(0).get()) is Some(_)) { w.is_alive() } else { false }
}

fn while_is() -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  let mut r = false
  while (Some(xs.remove(0).get()) is Some(_)) == true {
    r = w.is_alive()
    break
  }
  r
}

fn guard_is() -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  guard (Some(xs.remove(0).get()) is Some(_)) == true else { return false }
  w.is_alive()
}

fn and_is(ok : Bool) -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  if ok && (Some(xs.remove(0).get()) is Some(_)) == true { w.is_alive() } else { false }
}

fn match_guard(k : Int) -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  match k {
    1 if (Some(xs.remove(0).get()) is Some(_)) == true => w.is_alive()
    _ => false
  }
}

fn reassigned() -> Bool {
  let mut s = Strong::new(7)
  let w = s.downgrade()
  if (Some(s) is Some(_)) == true {
    s = Strong::new(8)
    w.is_alive()
  } else {
    false
  }
}

fn nested_and(ok : Bool) -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  (ok && (Some(xs.remove(0).get()) is Some(_)) == true) && w.is_alive()
}

fn get_is() -> Bool {
  let (m, w) = mk_map()
  if m.get(1) is Some(_) { m.clear(); w.is_alive() } else { false }
}

fn key_is_none() -> Bool {
  let (m, _) = mk_map()
  let xs = [Strong::new(2)]
  let w = xs[0].downgrade()
  if m.get(xs.remove(0).get()) is None { w.is_alive() } else { false }
}

fn index_of_is() -> Bool {
  let arr = [1, 2]
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  if arr.index_of(xs.remove(0).get()) is Some(_) { w.is_alive() } else { false }
}

fn get_is_arg() -> Bool {
  let (m, w) = mk_map()
  both(m.get(1) is Some(_), { m.clear(); w.is_alive() })
}

fn contains_get() -> Bool {
  let (m, w) = mk_map()
  if m.contains(1) { let x = m[1].get(); m.clear(); w.is_alive() && x == 5 } else { false }
}

fn same_branches() -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  if Some(xs.remove(0).get()) is Some(_) { w.is_alive() } else { w.is_alive() }
}

pub fn is_some_arg() -> Bool {
  let (m, w) = mk_map()
  both(m.get(1).is_some(), { m.clear(); w.is_alive() })
}

pub fn copy_length_arg() -> Bool {
  let xs = [Strong::new(1)]
  let w = xs[0].downgrade()
  both(xs.copy().length() == 1, { xs.clear(); w.is_alive() })
}

fn or_fallback(x : Option[Int], fallback : dyn Show) -> dyn Show {
  match x { Some(v) => v, None => fallback }
}

fn ok_fallback(x : Result[Int, Int], fallback : dyn Show) -> dyn Show {
  match x { Ok(v) => v, Err(_) => fallback }
}

pub fn main(w : World) -> Unit {
  let a = tf(if_and()) + tf(if_arg()) + tf(eq_true()) + tf(not_not()) + tf(while_is()) + tf(guard_is()) + tf(and_is(true)) + tf(match_guard(1)) + tf(reassigned()) + tf(nested_and(true))
  let b = tf(get_is()) + tf(key_is_none()) + tf(index_of_is()) + tf(get_is_arg()) + tf(contains_get()) + tf(same_branches())
  io_println(w, a + ":" + b + ":" + or_fallback(None, 3).show() + ok_fallback(Err(1), 4).show())
}
EOF
RP_WANT="FFFFFFFFFF:TTTTFT:34"
RP_RUN="$("$PIONC" run "$RP_DIR/orig.pion")"
RP_REL="$("$PIONC" run --release "$RP_DIR/orig.pion")"
[ "$RP_RUN" = "$RP_WANT" ] || { echo "FAIL: release-point fixture printed '$RP_RUN', want '$RP_WANT'" >&2; exit 1; }
[ "$RP_REL" = "$RP_WANT" ] || { echo "FAIL: release-point fixture --release printed '$RP_REL', want '$RP_WANT'" >&2; exit 1; }
RP_HASH_BEFORE="$(file_sha256 "$RP_DIR/orig.pion")"
RP_FIX="$("$PIONC" lint --fix --json "$RP_DIR/orig.pion")" || { echo "FAIL: release-point --fix exited $?: $RP_FIX" >&2; exit 1; }
[ "$RP_HASH_BEFORE" = "$(file_sha256 "$RP_DIR/orig.pion")" ] || { echo "FAIL: release-point --fix modified orig.pion: $RP_FIX" >&2; exit 1; }
[ "$("$PIONC" run "$RP_DIR/orig.pion")" = "$RP_WANT" ] || { echo "FAIL: release-point fixture output changed after --fix" >&2; exit 1; }
[ "$("$PIONC" run --release "$RP_DIR/orig.pion")" = "$RP_WANT" ] || { echo "FAIL: release-point fixture --release output changed after --fix" >&2; exit 1; }
python3 -S - "$RP_FIX" "$RP_DIR" <<'PYEOF'
import json, os, sys
d, out_dir = json.loads(sys.argv[1]), sys.argv[2]
assert d.get("ok") is True and d.get("fixed") == 0 and d.get("files", []) == [] and d.get("diagnostics") == [], f"release-point --fix must write nothing and lint clean: {d}"
with open(os.path.join(out_dir, "orig.pion"), encoding="utf-8") as f:
    src = f.read()
moved = [
    ("  (if xs.remove(0).get() { true } else { false }) && w.is_alive()\n", "  (xs.remove(0).get()) && w.is_alive()\n"),
    ("  both(if xs.remove(0).get() { true } else { false }, w.is_alive())\n", "  both(xs.remove(0).get(), w.is_alive())\n"),
    ("  if (Some(xs.remove(0).get()) is Some(_)) == true { w.is_alive() } else { false }\n", "  if (Some(xs.remove(0).get()) is Some(_)) { w.is_alive() } else { false }\n"),
    ("  if !!(Some(xs.remove(0).get()) is Some(_)) { w.is_alive() } else { false }\n", "  if (Some(xs.remove(0).get()) is Some(_)) { w.is_alive() } else { false }\n"),
    ("  while (Some(xs.remove(0).get()) is Some(_)) == true {\n", "  while (Some(xs.remove(0).get()) is Some(_)) {\n"),
    ("  guard (Some(xs.remove(0).get()) is Some(_)) == true else { return false }\n", "  guard (Some(xs.remove(0).get()) is Some(_)) else { return false }\n"),
    ("  if ok && (Some(xs.remove(0).get()) is Some(_)) == true { w.is_alive() } else { false }\n", "  if ok && (Some(xs.remove(0).get()) is Some(_)) { w.is_alive() } else { false }\n"),
    ("    1 if (Some(xs.remove(0).get()) is Some(_)) == true => w.is_alive()\n", "    1 if (Some(xs.remove(0).get()) is Some(_)) => w.is_alive()\n"),
    ("  if (Some(s) is Some(_)) == true {\n", "  if (Some(s) is Some(_)) {\n"),
    ("  (ok && (Some(xs.remove(0).get()) is Some(_)) == true) && w.is_alive()\n", "  (ok && (Some(xs.remove(0).get()) is Some(_))) && w.is_alive()\n"),
    ("  if m.get(1) is Some(_) { m.clear(); w.is_alive() } else { false }\n", "  if m.contains(1) { m.clear(); w.is_alive() } else { false }\n"),
    ("  if m.get(xs.remove(0).get()) is None { w.is_alive() } else { false }\n", "  if !m.contains(xs.remove(0).get()) { w.is_alive() } else { false }\n"),
    ("  if arr.index_of(xs.remove(0).get()) is Some(_) { w.is_alive() } else { false }\n", "  if arr.contains(xs.remove(0).get()) { w.is_alive() } else { false }\n"),
    ("  both(m.get(1) is Some(_), { m.clear(); w.is_alive() })\n", "  both(m.contains(1), { m.clear(); w.is_alive() })\n"),
    ("  if m.contains(1) { let x = m[1].get(); m.clear(); w.is_alive() && x == 5 } else { false }\n",
     "  if m.get(1) is Some(v) { let x = v.get(); m.clear(); w.is_alive() && x == 5 } else { false }\n"),
    ("  if Some(xs.remove(0).get()) is Some(_) { w.is_alive() } else { w.is_alive() }\n", "  let _ = Some(xs.remove(0).get()) is Some(_)\n  w.is_alive()\n"),
]
typed = [
    ("  match x { Some(v) => v, None => fallback }\n", "  x.unwrap_or(fallback)\n"),
    ("  match x { Ok(v) => v, Err(_) => fallback }\n", "  x.unwrap_or(fallback)\n"),
]
for name, rewrites in (("moved.pion", moved), ("typed.pion", typed)):
    text = src
    for old, new in rewrites:
        assert text.count(old) == 1, f"fixture line not found exactly once: {old!r}"
        text = text.replace(old, new)
    with open(os.path.join(out_dir, name), "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
PYEOF
RP_MOVED="$("$PIONC" run "$RP_DIR/moved.pion")"
[ "$RP_MOVED" = "TTTTTTTTTT:FFFFTF:34" ] || { echo "FAIL: release-point fixture no longer depends on the release points: '$RP_MOVED'" >&2; exit 1; }
set +e
RP_TYPED="$("$PIONC" check --json "$RP_DIR/typed.pion")"
RP_TYPED_RC=$?
set -e
[ "$RP_TYPED_RC" -ne 0 ] || { echo "FAIL: unwrap_or with a fallback of another type must not compile: $RP_TYPED" >&2; exit 1; }
python3 -S - "$RP_TYPED" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
got = [(x.get("line"), x.get("code")) for x in d.get("diagnostics", [])]
assert got == [(148, "E_TYPE_MISMATCH"), (152, "E_TYPE_MISMATCH")], f"unwrap_or rewrite diagnostics: {d}"
PYEOF

# 14. Opt-in diagnostic-only `--rule L_DEBUG_ASSERT_IN_TEST`: unknown/missing rules rejected
#     (incl. not swallowing flags), default lint zero-impact, accurate scoping (DTest, inline
#     test, *_test.pion helper, nested debug_assert; never prod fn or bench), zero edits on
#     --fix (while mandatory rules still fix), manifestless dir discovery (skipping nested
#     sub-packages), and --workspace manifest member coverage.
"$PIONC" lint --help | grep -q -- '--rule <code>' || fail "pionc lint --help missing --rule <code>"
for BAD_ARGS in "--rule BOGUS" "--rule=BOGUS" "--rule" "--rule=" "--rule L_DEBUG_ASSERT_IN_TEST --rule BOGUS"; do
  set +e
  # shellcheck disable=SC2086
  BAD_OUT="$("$PIONC" lint --json $BAD_ARGS "$SINGLE")"
  BAD_RC=$?
  set -e
  [ "$BAD_RC" -ne 0 ] || fail "expected non-zero rc for pionc lint $BAD_ARGS: $BAD_OUT"
  python3 -S - "$BAD_OUT" "$BAD_ARGS" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d.get("ok") is False, f"{sys.argv[2]}: expected ok=false JSON, got {d}"
PYEOF
done
set +e
BAD_SPACE_OUT="$("$PIONC" lint --json --rule "L_DEBUG_ASSERT_IN_TEST " "$SINGLE")"
BAD_SPACE_RC=$?
SWALLOW_JSON_OUT="$("$PIONC" lint --rule --json)"
SWALLOW_JSON_RC=$?
BARE_RULE_OUT="$("$PIONC" lint --json --rule)"
BARE_RULE_RC=$?
SWALLOW_FIX_OUT="$("$PIONC" lint --rule --fix --json)"
SWALLOW_FIX_RC=$?
BAD_FIX_OUT="$("$PIONC" lint --fix --json --rule BOGUS "$SINGLE")"
BAD_FIX_RC=$?
set -e
[ "$BAD_SPACE_RC" -ne 0 ] || fail "expected non-zero rc for trailing-space --rule: $BAD_SPACE_OUT"
[ "$SWALLOW_JSON_RC" -ne 0 ] || fail "expected non-zero rc for --rule --json: $SWALLOW_JSON_OUT"
[ "$BARE_RULE_RC" -ne 0 ] || fail "expected non-zero rc for trailing bare --rule: $BARE_RULE_OUT"
[ "$SWALLOW_FIX_RC" -ne 0 ] || fail "expected non-zero rc for --rule --fix --json: $SWALLOW_FIX_OUT"
[ "$BAD_FIX_RC" -ne 0 ] || fail "expected non-zero rc for --fix --rule BOGUS: $BAD_FIX_OUT"
python3 -S - "$BAD_SPACE_OUT" "$SWALLOW_JSON_OUT" "$BARE_RULE_OUT" "$SWALLOW_FIX_OUT" "$BAD_FIX_OUT" <<'PYEOF'
import json, sys
assert json.loads(sys.argv[1]).get("ok") is False, sys.argv[1]
for raw in sys.argv[2:4]:
    j = json.loads(raw)
    assert j.get("ok") is False and "requires a value" in j.get("error", ""), j
for raw in sys.argv[4:]:
    d = json.loads(raw)
    assert d.get("ok") is False and d.get("fixed") == 0 and d.get("files") == [] and d.get("diagnostics") == [], d
PYEOF

# Manifest package: default silent, opt-in reports inline test + helper + nested (not prod fn / bench),
# --fix never edits debug_assert while still applying mandatory L_UNUSED_MUT edits.
DA_OPT="$TMP_DIR/da_opt_pkg"
mkdir -p "$DA_OPT/src"
wf > "$DA_OPT/pion.toml" <<'EOF'
[package]
name = "da_opt_pkg"
version = "0.1.0"
EOF
wf > "$DA_OPT/src/lib.pion" <<'EOF'
pub fn double(x : Int) -> Int {
  let mut y = x * 2
  debug_assert(y >= 0, "prod")
  y
}
bench "prod bench" {
  bench_loop {
    debug_assert(false, "bp")
  }
}
test "inline check" {
  debug_assert(double(2) == 4, "inline")
}
EOF
wf > "$DA_OPT/src/lib_test.pion" <<'EOF'
fn helper(x : Int) -> Unit {
  debug_assert(double(x) == x * 2, "helper")
}
bench "test bench" {
  bench_loop {
    debug_assert(false, "bt")
  }
}
test "main and nested" {
  helper(3)
  debug_assert(true, { debug_assert(false, "inner"); "outer" })
}
EOF
DA_LIB_TEST_ORIG="$(cat "$DA_OPT/src/lib_test.pion")"
# Default lint ignores debug_assert in tests and reports only mandatory L_UNUSED_MUT.
set +e
DA_DEF_OUT="$("$PIONC" lint --json "$DA_OPT")"
DA_DEF_RC=$?
set -e
[ "$DA_DEF_RC" -eq 1 ] || fail "da_opt default lint expected rc=1 (L_UNUSED_MUT): $DA_DEF_OUT"
python3 -S - "$DA_DEF_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
codes = [x["code"] for x in d.get("diagnostics", [])]
assert codes == ["L_UNUSED_MUT"], f"default lint must not emit L_DEBUG_ASSERT_IN_TEST: {d}"
PYEOF
# --fix --rule L_DEBUG_ASSERT_IN_TEST fixes L_UNUSED_MUT in src/lib.pion and leaves all debug_assert intact.
set +e
DA_FIX_OUT="$("$PIONC" lint --fix --json --rule L_DEBUG_ASSERT_IN_TEST --rule=L_DEBUG_ASSERT_IN_TEST "$DA_OPT")"
DA_FIX_RC=$?
set -e
[ "$DA_FIX_RC" -eq 1 ] || fail "da_opt --fix expected rc=1 with remaining diagnostics: $DA_FIX_OUT"
python3 -S - "$DA_FIX_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d.get("fixed") == 1, f"expected fixed=1 (L_UNUSED_MUT only), got {d}"
diags = d.get("diagnostics", [])
assert len(diags) == 4, f"expected 4 diagnostic-only findings (inline + helper + outer + inner), got {d}"
for x in diags:
    assert x["code"] == "L_DEBUG_ASSERT_IN_TEST" and not x.get("edits"), x
locs = {(x["file"].split("/")[-1], x["line"]) for x in diags}
assert locs == {("lib.pion", 12), ("lib_test.pion", 2), ("lib_test.pion", 11)}, locs
PYEOF
grep -Fxq '  let y = x * 2' "$DA_OPT/src/lib.pion" || fail "L_UNUSED_MUT was not fixed alongside opt-in rule!"
grep -Fxq '  debug_assert(y >= 0, "prod")' "$DA_OPT/src/lib.pion" || fail "prod debug_assert was modified!"
grep -Fxq '  debug_assert(double(2) == 4, "inline")' "$DA_OPT/src/lib.pion" || fail "inline debug_assert was modified!"
[ "$(cat "$DA_OPT/src/lib_test.pion")" = "$DA_LIB_TEST_ORIG" ] || fail "lib_test.pion was modified by diagnostic-only rule!"

# Second --fix run must be a no-op (fixed: 0).
set +e
DA_FIX2_OUT="$("$PIONC" lint --fix --json --rule L_DEBUG_ASSERT_IN_TEST "$DA_OPT")"
DA_FIX2_RC=$?
set -e
[ "$DA_FIX2_RC" -eq 1 ] || fail "da_opt second --fix expected rc=1: $DA_FIX2_OUT"
python3 -S - "$DA_FIX2_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d.get("fixed") == 0 and d.get("files") == [] and len(d.get("diagnostics", [])) == 4, d
PYEOF

# Manifestless directory discovers *_test.pion in root/src/tests and skips nested src/pion.toml & tests/pion.toml.
DA_DIR="$TMP_DIR/da_dir_discover"
mkdir -p "$DA_DIR/src" "$DA_DIR/tests"
wf > "$DA_DIR/root.pion" <<'EOF'
pub fn ok() -> Bool { true }
test "root inline" {
  debug_assert(ok(), "root")
}
EOF
wf > "$DA_DIR/root_test.pion" <<'EOF'
test "root test" {
  debug_assert(ok(), "root_test")
}
EOF
wf > "$DA_DIR/src/pion.toml" <<'EOF'
[package]
name = "nested_src_pkg"
version = "0.1.0"
EOF
wf > "$DA_DIR/src/sub_test.pion" <<'EOF'
test "nested src test" {
  debug_assert(false, "skip_src")
}
EOF
wf > "$DA_DIR/tests/pion.toml" <<'EOF'
[package]
name = "nested_tests_pkg"
version = "0.1.0"
EOF
wf > "$DA_DIR/tests/sub2_test.pion" <<'EOF'
test "nested tests test" {
  debug_assert(false, "skip_tests")
}
EOF
DA_DIR_ROOT_ORIG="$(cat "$DA_DIR/root.pion")"
DA_DIR_TEST_ORIG="$(cat "$DA_DIR/root_test.pion")"
set +e
DA_DIR_OUT="$("$PIONC" lint --fix --json --rule L_DEBUG_ASSERT_IN_TEST "$DA_DIR")"
DA_DIR_RC=$?
set -e
[ "$DA_DIR_RC" -eq 1 ] || fail "da_dir expected rc=1: $DA_DIR_OUT"
python3 -S - "$DA_DIR_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d.get("fixed") == 0 and d.get("files") == [], d
diags = d.get("diagnostics", [])
assert len(diags) == 2, f"expected only root.pion and root_test.pion (nested subpkgs skipped), got {d}"
files = {x["file"].split("/")[-1] for x in diags}
assert files == {"root.pion", "root_test.pion"} and all(x["code"] == "L_DEBUG_ASSERT_IN_TEST" and not x.get("edits") for x in diags), d
PYEOF
[ "$(cat "$DA_DIR/root.pion")" = "$DA_DIR_ROOT_ORIG" ] || fail "da_dir modified root.pion!"
[ "$(cat "$DA_DIR/root_test.pion")" = "$DA_DIR_TEST_ORIG" ] || fail "da_dir modified root_test.pion!"

# Workspace mode: `--workspace --rule L_DEBUG_ASSERT_IN_TEST` reports across members with 0 edits.
DA_WS="$TMP_DIR/da_ws"
mkdir -p "$DA_WS/m1/src" "$DA_WS/m2/src"
wf > "$DA_WS/pion.toml" <<'EOF'
[workspace]
members = ["m1", "m2"]
default-members = ["m1"]
EOF
wf > "$DA_WS/m1/pion.toml" <<'EOF'
[package]
name = "m1"
version = "0.1.0"
EOF
wf > "$DA_WS/m1/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
test "m1 inline" {
  debug_assert(one() == 1, "m1")
}
EOF
wf > "$DA_WS/m2/pion.toml" <<'EOF'
[package]
name = "m2"
version = "0.1.0"
EOF
wf > "$DA_WS/m2/src/lib.pion" <<'EOF'
pub fn two() -> Int { 2 }
EOF
wf > "$DA_WS/m2/src/lib_test.pion" <<'EOF'
test "m2 test" {
  debug_assert(two() == 2, "m2")
}
EOF
set +e
DA_WS_OUT="$("$PIONC" lint --workspace --json --rule L_DEBUG_ASSERT_IN_TEST "$DA_WS")"
DA_WS_RC=$?
set -e
[ "$DA_WS_RC" -eq 1 ] || fail "da_ws expected rc=1: $DA_WS_OUT"
python3 -S - "$DA_WS_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
diags = d.get("diagnostics", [])
assert len(diags) == 2, f"expected 2 workspace diagnostics, got {d}"
assert all(x["code"] == "L_DEBUG_ASSERT_IN_TEST" and not x.get("edits") for x in diags), d
paths = sorted(x["file"].split("/da_ws/")[-1] for x in diags)
assert paths == ["m1/src/lib.pion", "m2/src/lib_test.pion"], paths
PYEOF

# Positive case: manifestless directory without nested `pion.toml` discovers `src/**/*_test.pion` and `tests/**/*_test.pion`
# while skipping nested `tests/subpkg/pion.toml`, `tests/.hidden/`, `tests/loop`, and non-test `tests/fixtures/*.pion`.
DA_DIR_POS="$TMP_DIR/da_dir_plain"
mkdir -p "$DA_DIR_POS/src" "$DA_DIR_POS/tests/a/b" "$DA_DIR_POS/tests/subpkg/inner" "$DA_DIR_POS/tests/.hidden" "$DA_DIR_POS/tests/fixtures"
wf > "$DA_DIR_POS/root.pion" <<'EOF'
pub fn ok() -> Bool { true }
EOF
wf > "$DA_DIR_POS/src/s_test.pion" <<'EOF'
test "src test" {
  debug_assert(ok(), "from_src")
}
EOF
wf > "$DA_DIR_POS/tests/t_test.pion" <<'EOF'
test "tests test" {
  debug_assert(ok(), "from_tests")
}
EOF
wf > "$DA_DIR_POS/tests/a/b/deep_test.pion" <<'EOF'
test "nested tests test" {
  debug_assert(ok(), "from_nested_tests")
}
EOF
wf > "$DA_DIR_POS/tests/subpkg/pion.toml" <<'EOF'
[package]
name = "da_tsub"
version = "0.1.0"
EOF
wf > "$DA_DIR_POS/tests/subpkg/inner/skip_test.pion" <<'EOF'
test "skip subpkg" {
  debug_assert(false, "skip")
}
EOF
wf > "$DA_DIR_POS/tests/.hidden/skip_test.pion" <<'EOF'
test "skip hidden" {
  debug_assert(false, "skip")
}
EOF
wf > "$DA_DIR_POS/tests/fixtures/bad.pion" <<'EOF'
invalid syntax !!!
EOF
ln -s .. "$DA_DIR_POS/tests/loop"
set +e
DA_DIR_POS_OUT="$("$PIONC" lint --json --rule L_DEBUG_ASSERT_IN_TEST "$DA_DIR_POS")"
DA_DIR_POS_RC=$?
set -e
[ "$DA_DIR_POS_RC" -eq 1 ] || fail "da_dir_plain expected rc=1: $DA_DIR_POS_OUT"
python3 -S - "$DA_DIR_POS_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
diags = d.get("diagnostics", [])
assert len(diags) == 3 and all(x["code"] == "L_DEBUG_ASSERT_IN_TEST" and not x.get("edits") for x in diags), d
paths = sorted(x["file"].split("/da_dir_plain/")[-1] for x in diags)
assert paths == ["src/s_test.pion", "tests/a/b/deep_test.pion", "tests/t_test.pion"], paths
PYEOF

# Lock-synchronized concurrent modification guard for manifestless extra test files:
# mutating `tests/a_test.pion` while `pionc lint --fix --rule L_DEBUG_ASSERT_IN_TEST`
# blocks on `lint-fix.lock` must abort with ok:false, fixed:0, and untouched `root.pion`.
DA_LOCK_DIR="$TMP_DIR/da_dir_lock_race"
DA_LOCK_CACHE="$TMP_DIR/da_dir_lock_cache"
mkdir -p "$DA_LOCK_DIR/tests" "$DA_LOCK_CACHE"
wf > "$DA_LOCK_DIR/root.pion" <<'EOF'
pub fn f(x : Int) -> Int {
  let mut y = x + 1
  y
}
EOF
wf > "$DA_LOCK_DIR/tests/a_test.pion" <<'EOF'
test "valid test before race" {
  debug_assert(f(1) == 2, "ok")
}
EOF
python3 -S - "$PIONC" "$DA_LOCK_DIR" "$DA_LOCK_CACHE" <<'PYEOF'
import fcntl, json, os, subprocess, sys, time

pionc, pkg_dir, cache_dir = sys.argv[1], sys.argv[2], sys.argv[3]
lock_path = os.path.join(cache_dir, "lint-fix.lock")
root_f = os.path.join(pkg_dir, "root.pion")
test_f = os.path.join(pkg_dir, "tests", "a_test.pion")
orig_root = open(root_f, "r", encoding="utf-8").read()

def proc_has_lock_open(pid, target_path):
    real_target = os.path.realpath(target_path)
    fd_dir = f"/proc/{pid}/fd"
    if os.path.isdir(fd_dir):
        try:
            for name in os.listdir(fd_dir):
                try:
                    if os.path.realpath(os.readlink(os.path.join(fd_dir, name))) == real_target:
                        return True
                except OSError:
                    pass
        except OSError:
            pass
        return False
    try:
        res = subprocess.run(["lsof", "-Fn", "-p", str(pid)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=5)
        return os.path.basename(target_path) in res.stdout
    except Exception:
        return False

lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
proc = None
try:
    fcntl.flock(lock_fd, fcntl.LOCK_EX)
    env = os.environ.copy()
    env["PION_CACHE_DIR"] = cache_dir
    proc = subprocess.Popen(
        [pionc, "lint", "--fix", "--json", "--rule", "L_DEBUG_ASSERT_IN_TEST", pkg_dir],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    deadline = time.monotonic() + 30.0
    opened = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate()
            raise AssertionError(f"pionc exited early before waiting on lock: rc={proc.returncode} out={out} err={err}")
        if proc_has_lock_open(proc.pid, lock_path):
            opened = True
            break
        time.sleep(0.01)
    assert opened, "timed out waiting for pionc to block on lint-fix.lock"

    # Mutate extra test file into a type error while commit lock is held.
    with open(test_f, "w", encoding="utf-8") as tf:
        tf.write('test "broken" {\n  let x : Int = "not_int"\n}\n')

    fcntl.flock(lock_fd, fcntl.LOCK_UN)
    out, err = proc.communicate(timeout=30)
    assert proc.returncode != 0, f"expected non-zero exit on concurrent test edit, got {proc.returncode}: out={out} err={err}"
    d = json.loads(out)
    assert d.get("ok") is False, d
    assert d.get("fixed") == 0, d
    assert d.get("files") == [], d
    assert d.get("diagnostics") == [], d
    assert open(root_f, "r", encoding="utf-8").read() == orig_root, "root.pion was modified despite concurrent test edit!"
finally:
    if proc is not None and proc.poll() is None:
        proc.kill()
        proc.wait()
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
    except OSError:
        pass
    os.close(lock_fd)
PYEOF

# Symlinked package root must still succeed under `pionc lint --fix`.
SYM_ROOT_REAL="$TMP_DIR/sym_root_real"
SYM_ROOT_LINK="$TMP_DIR/sym_root_link"
mkdir -p "$SYM_ROOT_REAL/src"
wf > "$SYM_ROOT_REAL/pion.toml" <<'EOF'
[package]
name = "sym_root_pkg"
version = "0.1.0"
EOF
wf > "$SYM_ROOT_REAL/src/main.pion" <<'EOF'
pub fn f() -> Int {
  let mut x = 1
  x
}
EOF
ln -s "$SYM_ROOT_REAL" "$SYM_ROOT_LINK"
SYM_ROOT_OUT="$("$PIONC" lint --fix --json "$SYM_ROOT_LINK")"
printf '%s' "$SYM_ROOT_OUT" | grep -q '"ok":true' || { echo "FAIL: symlink root lint --fix ok: $SYM_ROOT_OUT" >&2; exit 1; }
printf '%s' "$SYM_ROOT_OUT" | grep -q '"fixed":1' || { echo "FAIL: symlink root lint --fix fixed: $SYM_ROOT_OUT" >&2; exit 1; }

# P1-1: `outer/src -> child/src` (where `outer/child/pion.toml` exists) must NOT
# allow `pionc lint --fix outer` to edit `outer/child/src/deep/a.pion`.
P11_OUTER="$TMP_DIR/p11_outer"
P11_CHILD="$P11_OUTER/child"
mkdir -p "$P11_CHILD/src/deep"
wf > "$P11_OUTER/pion.toml" <<'EOF'
[package]
name = "p11_outer"
version = "0.1.0"
EOF
wf > "$P11_CHILD/pion.toml" <<'EOF'
[package]
name = "p11_child"
version = "0.1.0"
EOF
wf > "$P11_CHILD/src/deep/a.pion" <<'EOF'
pub fn a() -> Int {
  let mut unused = 1
  unused
}
EOF
cp "$P11_CHILD/src/deep/a.pion" "$TMP_DIR/p11_orig.pion"
ln -s "$P11_CHILD/src" "$P11_OUTER/src"
P11_OUT="$("$PIONC" lint --fix --json "$P11_OUTER")"
printf '%s' "$P11_OUT" | grep -q '"ok":true' || { echo "FAIL: P1-1 ok: $P11_OUT" >&2; exit 1; }
printf '%s' "$P11_OUT" | grep -q '"fixed":0' || { echo "FAIL: P1-1 fixed: $P11_OUT" >&2; exit 1; }
cmp -s "$P11_CHILD/src/deep/a.pion" "$TMP_DIR/p11_orig.pion" || { echo "FAIL: P1-1 modified child sub-package file! out=$P11_OUT" >&2; exit 1; }

# P1-2: manifestless directory target `d/src -> ../shared` must NOT allow
# `lint --fix --wrap-unsafe` to edit external `shared/sub/t_test.pion`.
P12_ROOT="$TMP_DIR/p12_root"
P12_D="$P12_ROOT/d"
P12_SHARED="$P12_ROOT/shared"
mkdir -p "$P12_D" "$P12_SHARED/sub"
wf > "$P12_D/main.pion" <<'EOF'
unsafe fn raw(x : Int) -> Int { x }
EOF
wf > "$P12_SHARED/sub/t_test.pion" <<'EOF'
test "t" { let _ = raw(1) }
EOF
cp "$P12_SHARED/sub/t_test.pion" "$TMP_DIR/p12_orig.pion"
ln -s "../shared" "$P12_D/src"
P12_RC=0
P12_OUT="$("$PIONC" lint --fix --wrap-unsafe --json "$P12_D")" || P12_RC=$?
[ "$P12_RC" -eq 1 ] || { echo "FAIL: P1-2 rc=$P12_RC out=$P12_OUT" >&2; exit 1; }
printf '%s' "$P12_OUT" | grep -q '"ok":false' || { echo "FAIL: P1-2 ok: $P12_OUT" >&2; exit 1; }
printf '%s' "$P12_OUT" | grep -q '"fixed":0' || { echo "FAIL: P1-2 fixed: $P12_OUT" >&2; exit 1; }
printf '%s' "$P12_OUT" | grep -q '"files":\[\]' || { echo "FAIL: P1-2 files: $P12_OUT" >&2; exit 1; }
printf '%s' "$P12_OUT" | grep -q '"code":"E_UNSAFE_REQUIRED"' || { echo "FAIL: P1-2 diag: $P12_OUT" >&2; exit 1; }
cmp -s "$P12_SHARED/sub/t_test.pion" "$TMP_DIR/p12_orig.pion" || { echo "FAIL: P1-2 modified external shared/sub/t_test.pion! out=$P12_OUT" >&2; exit 1; }

# Regression 3: PION_CACHE_DIR inside a manifestless directory target must not
# trigger `directory contents changed` when `lint --fix` creates `d/cache/`.
REG3_D="$TMP_DIR/reg3_d"
mkdir -p "$REG3_D"
wf > "$REG3_D/a.pion" <<'EOF'
pub fn f() -> Int {
  let mut x = 1
  x
}
EOF
REG3_OUT="$(PION_CACHE_DIR="$REG3_D/cache" "$PIONC" lint --fix --json "$REG3_D")"
printf '%s' "$REG3_OUT" | grep -q '"ok":true' || { echo "FAIL: reg3 cache-in-dir ok: $REG3_OUT" >&2; exit 1; }
printf '%s' "$REG3_OUT" | grep -q '"fixed":1' || { echo "FAIL: reg3 cache-in-dir fixed: $REG3_OUT" >&2; exit 1; }

# Minor 1: inactive `[targets]` rule pointing inside `src/` sub-package (`src/pion.toml`)
# must be skipped without reading or failing on syntax errors inside `src/b.pion`.
MIN1_APP="$TMP_DIR/min1_app"
mkdir -p "$MIN1_APP/src"
wf > "$MIN1_APP/pion.toml" <<'EOF'
[package]
name = "min1_app"
version = "0.1.0"

[targets]
"src/b.pion" = ["wasm32"]
EOF
wf > "$MIN1_APP/main.pion" <<'EOF'
unsafe fn raw(x : Int) -> Int { x }
pub fn ok() -> Int { raw(1) }
EOF
wf > "$MIN1_APP/src/pion.toml" <<'EOF'
[package]
name = "min1_sub"
version = "0.1.0"
EOF
wf > "$MIN1_APP/src/b.pion" <<'EOF'
invalid syntax !!!
EOF
MIN1_OUT="$("$PIONC" lint --fix --wrap-unsafe --json "$MIN1_APP")"
printf '%s' "$MIN1_OUT" | grep -q '"ok":true' || { echo "FAIL: minor1 inactive subpkg target: $MIN1_OUT" >&2; exit 1; }
printf '%s' "$MIN1_OUT" | grep -q '"fixed":1' || { echo "FAIL: minor1 wrap-unsafe fixed: $MIN1_OUT" >&2; exit 1; }

# P2-1: overlapping directory targets `d d/src` must keep flat and recursive
# snapshots disjoint so `lint --fix --wrap-unsafe` commits cleanly under lock.
P21_D="$TMP_DIR/p21_d"
mkdir -p "$P21_D/src/sub"
wf > "$P21_D/main.pion" <<'EOF'
unsafe fn raw(x : Int) -> Int { x }
pub fn ok() -> Int { raw(1) }
EOF
P21_OUT="$("$PIONC" lint --fix --wrap-unsafe --json "$P21_D" "$P21_D/src")"
printf '%s' "$P21_OUT" | grep -q '"ok":true' || { echo "FAIL: P2-1 overlapping dirs ok: $P21_OUT" >&2; exit 1; }
printf '%s' "$P21_OUT" | grep -q '"fixed":1' || { echo "FAIL: P2-1 overlapping dirs fixed: $P21_OUT" >&2; exit 1; }

# P2-2 + P2-3: `. d` and `d .` (where `d -> ../shared`) must both discover
# `d/a.pion` with owner `d` regardless of argument order.
P22_ORDER_A="$TMP_DIR/p22_order_a"
P22_SH_A="$TMP_DIR/p22_sh_a"
mkdir -p "$P22_ORDER_A" "$P22_SH_A"
wf > "$P22_SH_A/a.pion" <<'EOF'
pub fn f() -> Int {
  let mut x = 1
  x
}
EOF
ln -s "$P22_SH_A" "$P22_ORDER_A/d"
P22_OUT_A="$(cd "$P22_ORDER_A" && "$PIONC" lint --fix --json . d)"
printf '%s' "$P22_OUT_A" | grep -q '"ok":true' || { echo "FAIL: P2-2 (. d) ok: $P22_OUT_A" >&2; exit 1; }
printf '%s' "$P22_OUT_A" | grep -q '"fixed":1' || { echo "FAIL: P2-2 (. d) fixed: $P22_OUT_A" >&2; exit 1; }

P22_ORDER_B="$TMP_DIR/p22_order_b"
P22_SH_B="$TMP_DIR/p22_sh_b"
mkdir -p "$P22_ORDER_B" "$P22_SH_B"
wf > "$P22_SH_B/a.pion" <<'EOF'
pub fn f() -> Int {
  let mut x = 1
  x
}
EOF
ln -s "$P22_SH_B" "$P22_ORDER_B/d"
P22_OUT_B="$(cd "$P22_ORDER_B" && "$PIONC" lint --fix --json d .)"
printf '%s' "$P22_OUT_B" | grep -q '"ok":true' || { echo "FAIL: P2-2 (d .) ok: $P22_OUT_B" >&2; exit 1; }
printf '%s' "$P22_OUT_B" | grep -q '"fixed":1' || { echo "FAIL: P2-2 (d .) fixed: $P22_OUT_B" >&2; exit 1; }

# R5 P2-1: multi-directory discovery preserves all (cand_fp, owner_dir) candidates
# keyed by canonical file path so `d d/src/sub`, `d/src/sub d`, `d shared/sub`,
# and `shared/sub d` all pick the valid owner regardless of CLI order.
for pair in "d:d/src/sub" "d/src/sub:d" "d:shared/sub" "shared/sub:d"; do
  TAG="$(printf '%s' "$pair" | tr '/:' '_')"
  A="${pair%%:*}"
  B="${pair#*:}"
  R5_ROOT="$TMP_DIR/r5_multi_$TAG"
  mkdir -p "$R5_ROOT/d" "$R5_ROOT/shared/sub"
  wf > "$R5_ROOT/d/main.pion" <<'EOF'
unsafe fn raw(x : Int) -> Int { x }
EOF
  wf > "$R5_ROOT/shared/sub/t_test.pion" <<'EOF'
test "t" { let _ = raw(1) }
EOF
  ln -s "../shared" "$R5_ROOT/d/src"
  R5_OUT="$(cd "$R5_ROOT" && "$PIONC" lint --fix --wrap-unsafe --json "$A" "$B")"
  printf '%s' "$R5_OUT" | grep -q '"ok":true' || { echo "FAIL: R5 multi ($A $B) ok: $R5_OUT" >&2; exit 1; }
  printf '%s' "$R5_OUT" | grep -q '"fixed":1' || { echo "FAIL: R5 multi ($A $B) fixed: $R5_OUT" >&2; exit 1; }
done

# R5 P2-2: do not lexically fold `link/..` via `drv_abs_path` before filesystem checks.
R5_REAL="$TMP_DIR/r5_link_real"
R5_WORK="$TMP_DIR/r5_link_work"
mkdir -p "$R5_REAL/child" "$R5_WORK"
wf > "$R5_REAL/a.pion" <<'EOF'
pub fn f() -> Int {
  let mut x = 1
  x
}
EOF
ln -s "$R5_REAL/child" "$R5_WORK/link"
R5_LINK_OUT="$(cd "$R5_WORK" && "$PIONC" lint --fix --json link/..)"
printf '%s' "$R5_LINK_OUT" | grep -q '"ok":true' || { echo "FAIL: R5 link/.. ok: $R5_LINK_OUT" >&2; exit 1; }
printf '%s' "$R5_LINK_OUT" | grep -q '"fixed":1' || { echo "FAIL: R5 link/.. fixed: $R5_LINK_OUT" >&2; exit 1; }

# R6 Repro A: atomic `(cand_fp, owner_dir)` selection prevents cross-pairing
# `./src/sub/t_test.pion` with `../shared/sub` when `shared/sub/src/pion.toml` exists.
for pair in ".:../shared/sub" "../shared/sub:."; do
  TAG="$(printf '%s' "$pair" | tr '/.:' '_')"
  A="${pair%%:*}"
  B="${pair#*:}"
  R6A_ROOT="$TMP_DIR/r6_repro_a_$TAG"
  mkdir -p "$R6A_ROOT/d" "$R6A_ROOT/shared/sub/src"
  wf > "$R6A_ROOT/d/main.pion" <<'EOF'
unsafe fn raw(x : Int) -> Int { x }
EOF
  wf > "$R6A_ROOT/shared/sub/t_test.pion" <<'EOF'
test "t" { let _ = raw(1) }
EOF
  wf > "$R6A_ROOT/shared/sub/src/pion.toml" <<'EOF'
[package]
name = "sub_inner"
version = "0.1.0"
EOF
  ln -s "../shared" "$R6A_ROOT/d/src"
  R6A_OUT="$(cd "$R6A_ROOT/d" && "$PIONC" lint --fix --wrap-unsafe --json "$A" "$B")"
  printf '%s' "$R6A_OUT" | grep -q '"ok":true' || { echo "FAIL: R6 Repro A ($A $B) ok: $R6A_OUT" >&2; exit 1; }
  printf '%s' "$R6A_OUT" | grep -q '"fixed":1' || { echo "FAIL: R6 Repro A ($A $B) fixed: $R6A_OUT" >&2; exit 1; }
done

# R6 Repro B: atomic `(cand_fp, owner_dir)` selection prevents pairing regular
# `d/src/sub/t_test.pion` (outside `d`) with symlink `shared/alias_test.pion`.
R6B_ROOT="$TMP_DIR/r6_repro_b"
mkdir -p "$R6B_ROOT/d" "$R6B_ROOT/shared/sub"
wf > "$R6B_ROOT/d/main.pion" <<'EOF'
unsafe fn raw(x : Int) -> Int { x }
EOF
wf > "$R6B_ROOT/shared/sub/t_test.pion" <<'EOF'
test "t" { let _ = raw(1) }
EOF
cp "$R6B_ROOT/shared/sub/t_test.pion" "$TMP_DIR/r6b_orig.pion"
ln -s "../shared" "$R6B_ROOT/d/src"
ln -s "sub/t_test.pion" "$R6B_ROOT/shared/alias_test.pion"
R6B_RC=0
R6B_OUT="$(cd "$R6B_ROOT" && "$PIONC" lint --fix --wrap-unsafe --json d shared)" || R6B_RC=$?
[ "$R6B_RC" -eq 1 ] || { echo "FAIL: R6 Repro B rc=$R6B_RC out=$R6B_OUT" >&2; exit 1; }
printf '%s' "$R6B_OUT" | grep -q '"ok":false' || { echo "FAIL: R6 Repro B ok: $R6B_OUT" >&2; exit 1; }
printf '%s' "$R6B_OUT" | grep -q '"fixed":0' || { echo "FAIL: R6 Repro B fixed: $R6B_OUT" >&2; exit 1; }
printf '%s' "$R6B_OUT" | grep -q '"files":\[\]' || { echo "FAIL: R6 Repro B files: $R6B_OUT" >&2; exit 1; }
printf '%s' "$R6B_OUT" | grep -q '"code":"E_UNSAFE_REQUIRED"' || { echo "FAIL: R6 Repro B diag: $R6B_OUT" >&2; exit 1; }
cmp -s "$R6B_ROOT/shared/sub/t_test.pion" "$TMP_DIR/r6b_orig.pion" || { echo "FAIL: R6 Repro B modified shared/sub/t_test.pion! out=$R6B_OUT" >&2; exit 1; }

# Wave 1 idiom rules: diagnostics, --fix, and 2-round idempotency.
W1_FILE="$TMP_DIR/wave1_idioms.pion"
wf > "$W1_FILE" <<'EOF'
pub fn w1(a : Bool, s : String, sb : StringBuilder, other : StringBuilder, dst : Array[Int], src : Array[Int], m : Map[String, Int], k : String, o : Option[Int]) -> (Int, Bool) {
  let b1 = a == true
  let b2 = !!a
  let b3 = if a { false } else { true }
  if a {
    let _ = 1
  } else {}
  let _ = if a { 1 } else { 1 }
  let _ = if s == s { 1 } else { 0 }
  let b4 = match o { Some(_) => true, None => false }
  let _ = match o { Some(v) => v, None => 7 }
  let _ = s.to_string()
  let _ = sb.to_string().length()
  sb.write_string(other.to_string())
  sb.write_string(s + "!")
  let b5 = s.slice(0, 1) == "x"
  for x in src {
    dst.push(x)
  }
  let b6 = s.index_of("a") >= 0
  let v = if m.contains(k) {
    m.get(k).unwrap_or(0)
  } else {
    0
  }
  (v, b1 && b2 && !b3 && b4 && !b5 && b6)
}
pub fn w1_try(r : Result[Int, String]) -> Result[Int, String] {
  let x = match r { Ok(v) => v, Err(e) => return Err(e) }
  Ok(x)
}
pub fn main(w : World) -> Unit {
  let sb1 = StringBuilder()
  let sb2 = StringBuilder()
  sb2.write_string("B")
  let dst : Array[Int] = [1]
  let src : Array[Int] = [2, 3]
  let m : Map[String, Int] = Map([("k", 9)])
  let (v, b) = w1(true, "abc", sb1, sb2, dst, src, m, "k", Some(7))
  let t = w1_try(Ok(5)).unwrap_or(-1)
  io_println(w, v.to_string() + ":" + b.to_string() + ":" + t.to_string() + ":" + sb1.to_string() + ":" + dst.length().to_string())
}
EOF
set +e
W1_OUT="$("$PIONC" lint --json "$W1_FILE")"
W1_RC=$?
set -e
[ "$W1_RC" -ne 0 ] || { echo "FAIL: wave1_idioms expected non-zero rc" >&2; exit 1; }
for W1_CODE in L_BOOL_COMPARISON L_DOUBLE_NEGATION L_REDUNDANT_IF_BOOL L_EMPTY_ELSE L_IDENTICAL_BRANCHES L_SELF_COMPARISON L_MATCH_IS_PREDICATE L_MANUAL_TRY L_MANUAL_UNWRAP_OR L_REDUNDANT_TO_STRING L_SB_TO_STRING_LENGTH L_SB_WRITE_ALLOC L_SLICE_EQ_ALLOC L_PUSH_LOOP_EXTEND L_INDEX_OF_CONTAINS L_MAP_CONTAINS_THEN_GET; do
  printf '%s' "$W1_OUT" | grep -q "\"code\":\"$W1_CODE\"" || { echo "FAIL: wave1 missing $W1_CODE: $W1_OUT" >&2; exit 1; }
done
W1_RUN_BEFORE="$("$PIONC" run "$W1_FILE")"
set +e
W1_FIX1="$("$PIONC" lint --fix --json "$W1_FILE")"
W1_FIX2="$("$PIONC" lint --fix --json "$W1_FILE")"
set -e
printf '%s' "$W1_FIX1" | grep -q '"fixed":[1-9]' || { echo "FAIL: wave1 --fix expected fixes: $W1_FIX1" >&2; exit 1; }
printf '%s' "$W1_FIX2" | grep -q '"fixed":0' || { echo "FAIL: wave1 --fix not idempotent: $W1_FIX2" >&2; exit 1; }
python3 -S - "$W1_FIX2" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
codes = sorted(x["code"] for x in d.get("diagnostics", []))
want = ["L_IDENTICAL_BRANCHES", "L_MAP_CONTAINS_THEN_GET", "L_SELF_COMPARISON"]
if codes != want:
    sys.exit(f"FAIL: wave1 remaining codes mismatch: got {codes}, want {want}")
PYEOF
W1_RUN_AFTER="$("$PIONC" run "$W1_FILE")"
[ "$W1_RUN_BEFORE" = "$W1_RUN_AFTER" ] || { echo "FAIL: wave1 output changed after --fix: '$W1_RUN_BEFORE' vs '$W1_RUN_AFTER'" >&2; exit 1; }
"$PIONC" check "$W1_FILE" >/dev/null || { echo "FAIL: wave1 fixed file failed check" >&2; exit 1; }

# Non-overlapping bool wrapper edits: nested `!!` converges in 1 round via real CLI.
W1_BOOL="$TMP_DIR/wave1_nested_bool.pion"
wf > "$W1_BOOL" <<'EOF'
pub fn f(a : Bool, b : Bool, c : Bool, d : Bool) -> Bool {
  !!(a && !!(b && !!(c && !!d)))
}
pub fn main(w : World) -> Unit {
  io_println(w, f(true, true, true, false).to_string())
}
EOF
W1_BOOL_B="$("$PIONC" run "$W1_BOOL")"
W1_BOOL_F1="$("$PIONC" lint --fix --json "$W1_BOOL")" || true
W1_BOOL_F2="$("$PIONC" lint --fix --json "$W1_BOOL")"
python3 -S - "$W1_BOOL_F1" "$W1_BOOL_F2" <<'PYEOF'
import json, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert f1.get("fixed", 0) >= 4 and f1.get("diagnostics") == [], f"expected 1-round convergence, got f1={f1}"
assert f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"expected idempotent f2, got f2={f2}"
PYEOF
W1_BOOL_A="$("$PIONC" run "$W1_BOOL")"
[ "$W1_BOOL_B" = "$W1_BOOL_A" ] || { echo "FAIL: nested bool output changed: '$W1_BOOL_B' vs '$W1_BOOL_A'" >&2; exit 1; }

# Wave 2: L_RAW_HEX_PUSH (>= 16 triggers, 15 and test block exempt).
W2_FILE="$TMP_DIR/wave2_raw_hex.pion"
wf > "$W2_FILE" <<'EOF'
pub fn bad(xs : Array[Int]) -> Unit {
  xs.push(0x01); xs.push(0x02); xs.push(0x03); xs.push(0x04)
  xs.push(0x05); xs.push(0x06); xs.push(0x07); xs.push(0x08)
  xs.push(0x09); xs.push(0x0a); xs.push(0x0b); xs.push(0x0c)
  xs.push(0x0d); xs.push(0x0e); xs.push(0x0f); xs.push(0x10)
}
pub fn ok15(xs : Array[Int]) -> Unit {
  xs.push(0x01); xs.push(0x02); xs.push(0x03); xs.push(0x04)
  xs.push(0x05); xs.push(0x06); xs.push(0x07); xs.push(0x08)
  xs.push(0x09); xs.push(0x0a); xs.push(0x0b); xs.push(0x0c)
  xs.push(0x0d); xs.push(0x0e); xs.push(0x0f)
}
test "raw hex allowed in tests" {
  let xs : Array[Int] = []
  xs.push(0x01); xs.push(0x02); xs.push(0x03); xs.push(0x04)
  xs.push(0x05); xs.push(0x06); xs.push(0x07); xs.push(0x08)
  xs.push(0x09); xs.push(0x0a); xs.push(0x0b); xs.push(0x0c)
  xs.push(0x0d); xs.push(0x0e); xs.push(0x0f); xs.push(0x10)
  let _ = xs.length()
}
EOF
set +e
W2_OUT="$("$PIONC" lint --json "$W2_FILE")"
W2_RC=$?
set -e
[ "$W2_RC" -ne 0 ] || { echo "FAIL: wave2 expected non-zero rc" >&2; exit 1; }
python3 -S - "$W2_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
codes = [x["code"] for x in d.get("diagnostics", [])]
assert codes == ["L_RAW_HEX_PUSH"], f"expected single L_RAW_HEX_PUSH, got {d}"
assert d["diagnostics"][0]["line"] == 1 and not d["diagnostics"][0].get("edits"), d
PYEOF

# Wave 3A: L_MAP_GET_IS_SOME, L_TO_BYTES_ALLOC, extended L_SB_WRITE_ALLOC & L_SLICE_EQ_ALLOC.
W3A_FILE="$TMP_DIR/wave3a_idioms.pion"
wf > "$W3A_FILE" <<'EOF'
pub fn w3(m : Map[String, Int], k : String, sb : StringBuilder, s : String, v : StrView, d : Double, ch : Char, bs : Bytes) -> (Bool, Bool, Bytes, Int) {
  sb.write_string("d=" + d.to_string())
  sb.write_string(ch.to_string())
  sb.write_string(bs.to_string())
  (m.get(k).is_some(), v.to_string() == "a", sb.to_string().to_bytes(), s.to_bytes().length())
}
pub fn main(w : World) -> Unit {
  let m : Map[String, Int] = Map([("k", 7)])
  let sb = StringBuilder()
  let bs = "Z".to_bytes()
  let (has, eq, out, n) = w3(m, "k", sb, "abc", "a".view(0, 1), 1.5, '!', bs)
  io_println(w, has.to_string() + ":" + eq.to_string() + ":" + out.to_string() + ":" + n.to_string())
}
EOF
W3A_B="$("$PIONC" run "$W3A_FILE")"
[ "$W3A_B" = "true:true:d=1.5!Z:3" ] || { echo "FAIL: wave3a before output unexpected: '$W3A_B'" >&2; exit 1; }
set +e
W3A_F1="$("$PIONC" lint --fix --json "$W3A_FILE")"
W3A_F2="$("$PIONC" lint --fix --json "$W3A_FILE")"
set -e
python3 -S - "$W3A_F1" "$W3A_F2" <<'PYEOF'
import json, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert f1.get("fixed", 0) >= 6 and f1.get("diagnostics") == [], f"expected 1-round Wave 3A fix, got {f1}"
assert f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"expected idempotent Wave 3A f2, got {f2}"
PYEOF
W3A_A="$("$PIONC" run "$W3A_FILE")"
[ "$W3A_B" = "$W3A_A" ] || { echo "FAIL: wave3a output changed: '$W3A_B' vs '$W3A_A'" >&2; exit 1; }

# Wave 3A R3: atomic per-diagnostic edit groups prevent cross-diagnostic zero-width dedup bugs.
W3A_R3A="$TMP_DIR/wave3a_r3_bool.pion"
wf > "$W3A_R3A" <<'EOF'
pub fn f(m : Map[String, Int], k : String) -> (Bool, Bool) {
  (m.get(k).is_none() == false, m.get(k).is_none() != true)
}
pub fn main(w : World) -> Unit {
  let empty : Map[String, Int] = Map([])
  let full : Map[String, Int] = Map([("k", 1)])
  let (e1, e2) = f(empty, "k")
  let (f1, f2) = f(full, "k")
  io_println(w, e1.to_string() + ":" + e2.to_string() + ":" + f1.to_string() + ":" + f2.to_string())
}
EOF
R3A_B="$("$PIONC" run "$W3A_R3A")"
[ "$R3A_B" = "false:false:true:true" ] || { echo "FAIL: wave3a r3a before unexpected: '$R3A_B'" >&2; exit 1; }
set +e
R3A_F1="$("$PIONC" lint --fix --json "$W3A_R3A")"
R3A_F2="$("$PIONC" lint --fix --json "$W3A_R3A")"
set -e
python3 -S - "$R3A_F1" "$R3A_F2" "$W3A_R3A" <<'PYEOF'
import json, pathlib, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
src = pathlib.Path(sys.argv[3]).read_text()
assert f1.get("fixed", 0) > 0 and f1.get("diagnostics") == [], f"expected clean r3a f1, got {f1}"
assert f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"expected idempotent r3a f2, got {f2}"
assert "(m.contains(k), m.contains(k))" in src and "!m.contains(k)" not in src, f"unexpected r3a fixed source:\n{src}"
PYEOF
R3A_A="$("$PIONC" run "$W3A_R3A")"
[ "$R3A_B" = "$R3A_A" ] || { echo "FAIL: wave3a r3a output changed: '$R3A_B' vs '$R3A_A'" >&2; exit 1; }

W3A_R3B="$TMP_DIR/wave3a_r3_chain.pion"
wf > "$W3A_R3B" <<'EOF'
trait Back {
  fn back(self : Self, m : Map[String, Int]) -> Map[String, Int]
}
impl Back for Bool {
  fn back(self : Bool, m : Map[String, Int]) -> Map[String, Int] {
    if self { Map([]) } else { m }
  }
}
pub fn g(m : Map[String, Int], k : String) -> String {
  m.get(k).is_none().back(m).get(k).is_none().to_string()
}
pub fn main(w : World) -> Unit {
  let empty : Map[String, Int] = Map([])
  let full : Map[String, Int] = Map([("k", 1)])
  io_println(w, g(empty, "k") + ":" + g(full, "k"))
}
EOF
R3B_B="$("$PIONC" run "$W3A_R3B")"
[ "$R3B_B" = "true:false" ] || { echo "FAIL: wave3a r3b before unexpected: '$R3B_B'" >&2; exit 1; }
set +e
R3B_F1="$("$PIONC" lint --fix --json "$W3A_R3B")"
R3B_F2="$("$PIONC" lint --fix --json "$W3A_R3B")"
set -e
python3 -S - "$R3B_F1" "$R3B_F2" "$W3A_R3B" <<'PYEOF'
import json, pathlib, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
src = pathlib.Path(sys.argv[3]).read_text()
assert f1.get("fixed", 0) > 0 and f1.get("diagnostics") == [], f"expected clean r3b f1, got {f1}"
assert f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"expected idempotent r3b f2, got {f2}"
assert "(!(!m.contains(k)).back(m).contains(k)).to_string()" in src, f"unexpected r3b fixed source:\n{src}"
PYEOF
R3B_A="$("$PIONC" run "$W3A_R3B")"
[ "$R3B_B" = "$R3B_A" ] || { echo "FAIL: wave3a r3b output changed: '$R3B_B' vs '$R3B_A'" >&2; exit 1; }

# Wave 3A R4: 4 co-located L_IMPLICIT_IMPORT line inserts apply together in one pass.
R4_IMP="$TMP_DIR/wave3a_r4_imp"
mkdir -p "$R4_IMP/a/src" "$R4_IMP/b/src" "$R4_IMP/c/src" "$R4_IMP/d/src" "$R4_IMP/app/src"
for dp in a b c d; do
  wf > "$R4_IMP/$dp/pion.toml" <<EOF
[package]
name = "$dp"
version = "0.1.0"
EOF
  wf > "$R4_IMP/$dp/src/lib.pion" <<'EOF'
pub fn n() -> Int { 1 }
EOF
done
wf > "$R4_IMP/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
a = { path = "../a" }
b = { path = "../b" }
c = { path = "../c" }
d = { path = "../d" }
EOF
wf > "$R4_IMP/app/src/a.pion" <<'EOF'
import "a"
import "b"
import "c"
import "d"

pub fn fa() -> Int { a::n() + b::n() + c::n() + d::n() }
EOF
wf > "$R4_IMP/app/src/b.pion" <<'EOF'
pub fn fb() -> Int { a::n() + b::n() + c::n() + d::n() }
EOF
R4I_F1="$("$PIONC" lint --fix --json "$R4_IMP/app")"
R4I_F2="$("$PIONC" lint --fix --json "$R4_IMP/app")"
python3 -S - "$R4I_F1" "$R4I_F2" "$R4_IMP/app/src/b.pion" <<'PYEOF'
import json, pathlib, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
bsrc = pathlib.Path(sys.argv[3]).read_text()
assert f1.get("ok") is True and f1.get("fixed") == 4 and f1.get("diagnostics") == [], f"expected 4-import r4 f1, got {f1}"
assert f2.get("ok") is True and f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"expected idempotent r4 f2, got {f2}"
for dep in ("a", "b", "c", "d"):
    assert f'import "{dep}"' in bsrc, f"missing import {dep} in:\n{bsrc}"
PYEOF

# Wave 3A R4: 8 adjacent `.to_string()` deletions and `sb.to_string().to_bytes().{length,is_empty}()`.
R4_ADJ="$TMP_DIR/wave3a_r4_adj.pion"
wf > "$R4_ADJ" <<'EOF'
pub fn t8(s : String) -> String {
  s.to_string().to_string().to_string().to_string().to_string().to_string().to_string().to_string()
}
pub fn sb_len(sb : StringBuilder) -> (Int, Bool) {
  (sb.to_string().to_bytes().length(), sb.to_string().to_bytes().is_empty())
}
pub fn main(w : World) -> Unit {
  let sb = StringBuilder()
  sb.write_string(t8("hi"))
  let (n, empty) = sb_len(sb)
  io_println(w, n.to_string() + ":" + empty.to_string())
}
EOF
R4A_B="$("$PIONC" run "$R4_ADJ")"
[ "$R4A_B" = "2:false" ] || { echo "FAIL: wave3a r4 adj before unexpected: '$R4A_B'" >&2; exit 1; }
R4A_F1="$("$PIONC" lint --fix --json "$R4_ADJ")"
R4A_F2="$("$PIONC" lint --fix --json "$R4_ADJ")"
python3 -S - "$R4A_F1" "$R4A_F2" "$R4_ADJ" <<'PYEOF'
import json, pathlib, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
src = pathlib.Path(sys.argv[3]).read_text()
assert f1.get("ok") is True and f1.get("fixed") >= 12 and f1.get("diagnostics") == [], f"expected clean r4 adj f1, got {f1}"
assert f2.get("ok") is True and f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"expected idempotent r4 adj f2, got {f2}"
assert "pub fn t8(s : String) -> String {\n  s\n}" in src, f"unexpected t8:\n{src}"
assert "sb.length(), sb.is_empty()" in src, f"unexpected sb_len:\n{src}"
assert "sb.to_bytes().length()" not in src and "sb.to_bytes().is_empty()" not in src, f"leftover to_bytes:\n{src}"
PYEOF
R4A_A="$("$PIONC" run "$R4_ADJ")"
[ "$R4A_B" = "$R4A_A" ] || { echo "FAIL: wave3a r4 adj output changed: '$R4A_B' vs '$R4A_A'" >&2; exit 1; }

# Wave 3A R5: line-insert groups (L_IMPLICIT_IMPORT) run before deleting L_UNUSED_IMPORT.
R5_DIR="$TMP_DIR/wave3a_r5_imp"
mkdir -p "$R5_DIR/a/src" "$R5_DIR/b/src" "$R5_DIR/c/src" "$R5_DIR/app/src"
for dp in a b c; do
  wf > "$R5_DIR/$dp/pion.toml" <<EOF
[package]
name = "$dp"
version = "0.1.0"
EOF
  wf > "$R5_DIR/$dp/src/lib.pion" <<'EOF'
pub fn n() -> Int { 1 }
EOF
done
wf > "$R5_DIR/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
a = { path = "../a" }
b = { path = "../b" }
c = { path = "../c" }
EOF
wf > "$R5_DIR/app/src/a.pion" <<'EOF'
import "a"
pub fn fa() -> Int { b::n() }
EOF
wf > "$R5_DIR/app/src/b.pion" <<'EOF'
import "b"
import "c"
pub fn fb() -> Int { a::n() }
EOF
R5_F1="$("$PIONC" lint --fix --json "$R5_DIR/app")"
R5_F2="$("$PIONC" lint --fix --json "$R5_DIR/app")"
python3 -S - "$R5_F1" "$R5_F2" "$R5_DIR/app/src/a.pion" "$R5_DIR/app/src/b.pion" <<'PYEOF'
import json, pathlib, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
asrc, bsrc = pathlib.Path(sys.argv[3]).read_text(), pathlib.Path(sys.argv[4]).read_text()
assert f1.get("ok") is True and f1.get("fixed") == 5 and f1.get("diagnostics") == [], f"expected 5-fix r5 f1, got {f1}"
assert f2.get("ok") is True and f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"expected idempotent r5 f2, got {f2}"
aimps = [l.strip() for l in asrc.splitlines() if l.strip().startswith("import ")]
bimps = [l.strip() for l in bsrc.splitlines() if l.strip().startswith("import ")]
assert aimps == ['import "b"'], f"unexpected a.pion imports: {aimps}\n{asrc}"
assert bimps == ['import "a"'], f"unexpected b.pion imports: {bimps}\n{bsrc}"
PYEOF

# Wave 3B: L_IF_ELSE_LITERAL_CHAIN is diagnostic-only (no machine edit).
W3B_FILE="$TMP_DIR/wave3b_chain.pion"
wf > "$W3B_FILE" <<'EOF'
pub fn ch(c : Int) -> String {
  if c == 1 { "a" } else if c == 2 { "b" } else if c == 3 { "c" } else if c == 4 { "d" } else if c == 5 { "e" } else { "?" }
}
EOF
set +e
W3B_OUT="$("$PIONC" lint --json "$W3B_FILE")"
W3B_RC=$?
set -e
[ "$W3B_RC" -ne 0 ] || { echo "FAIL: wave3b expected non-zero rc" >&2; exit 1; }
python3 -S - "$W3B_OUT" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
codes = [x["code"] for x in d.get("diagnostics", [])]
assert codes == ["L_IF_ELSE_LITERAL_CHAIN"], f"expected single L_IF_ELSE_LITERAL_CHAIN, got {d}"
assert not d["diagnostics"][0].get("edits"), d
PYEOF

# Hardening regression: negative integer patterns and raw `#|` line strings.
BADFIX_FILE="$TMP_DIR/badfix.pion"
wf > "$BADFIX_FILE" <<'EOF'
pub fn negative(x : Int) -> Bool { if x is -1 { true } else { false } }
pub fn flipped(x : Int) -> Bool { if x is -1 { false } else { true } }
pub fn contains_bool(a : Array[Bool], x : Int) -> Bool { a.index_of(x is -1).is_some() }
pub fn is_equal(x : Int) -> Bool { x is -1 == true }
pub fn contains_raw(s : String) -> Bool {
  s.index_of(
    #|abc
  ) >= 0
}
pub fn fallback(x : Option[String]) -> String {
  match x {
    Some(v) => v
    None =>
      #|hello
  }
}
pub fn conditional(x : String) -> Bool {
  if x ==
  #|abc
  { true } else { false }
}
EOF
set +e
BF_FIX="$("$PIONC" lint --fix --json "$BADFIX_FILE")"
BF_RC=$?
set -e
[ "$BF_RC" -eq 1 ] || { echo "FAIL: badfix expected rc 1 (3 diag-only remaining), got $BF_RC: $BF_FIX" >&2; exit 1; }
"$PIONC" check "$BADFIX_FILE" >/dev/null
python3 -S - "$BF_FIX" "$BADFIX_FILE" <<'PYEOF'
import json, pathlib, sys
d = json.loads(sys.argv[1])
assert d.get("fixed", 0) >= 4, f"expected >= 4 fixes in badfix.pion, got {d}"
diags = d.get("diagnostics", [])
codes = [(x.get("line"), x.get("code")) for x in diags]
assert codes == [
    (8, "L_INDEX_OF_CONTAINS"),
    (11, "L_MANUAL_UNWRAP_OR"),
    (18, "L_REDUNDANT_IF_BOOL"),
], f"unexpected remaining diagnostics in badfix.pion: {d}"
for x in diags:
    assert not x.get("edits"), f"raw line string diag must not carry edits: {x}"
src = pathlib.Path(sys.argv[2]).read_text()
assert "pub fn negative(x : Int) -> Bool { (x is -1) }" in src, src
assert "pub fn flipped(x : Int) -> Bool { !(x is -1) }" in src, src
assert "pub fn contains_bool(a : Array[Bool], x : Int) -> Bool { a.contains(x is -1) }" in src, src
assert "pub fn is_equal(x : Int) -> Bool { (x is -1) }" in src, src
want_raw_tail = """pub fn contains_raw(s : String) -> Bool {
  s.index_of(
    #|abc
  ) >= 0
}
pub fn fallback(x : Option[String]) -> String {
  match x {
    Some(v) => v
    None =>
      #|hello
  }
}
pub fn conditional(x : String) -> Bool {
  if x ==
  #|abc
  { true } else { false }
}
"""
assert src.endswith(want_raw_tail), f"raw line string bodies were altered:\n{src!r}"
assert pathlib.Path(sys.argv[2]).read_bytes().endswith(want_raw_tail.encode("utf-8")), "raw line string bytes altered"
PYEOF

# Wave 4A: 4-deep nested `index_of(...).is_some()` converges in 1 `--fix` pass.
IO4_FILE="$TMP_DIR/io4_nested.pion"
wf > "$IO4_FILE" <<'EOF'
pub fn n4(a : Array[Bool], b : Bool) -> Bool {
  a.index_of(a.index_of(a.index_of(a.index_of(b).is_some()).is_some()).is_some()).is_some()
}
EOF
IO4_F1="$("$PIONC" lint --fix --json "$IO4_FILE")"
IO4_F2="$("$PIONC" lint --fix --json "$IO4_FILE")"
python3 -S - "$IO4_F1" "$IO4_F2" "$IO4_FILE" <<'PYEOF'
import json, pathlib, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert f1.get("ok") is True and f1.get("fixed") == 8 and f1.get("diagnostics") == [], f"expected 8-edit (4-diag) 1-pass io4, got {f1}"
assert f2.get("ok") is True and f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"expected idempotent io4 f2, got {f2}"
src = pathlib.Path(sys.argv[3]).read_text()
assert "a.contains(a.contains(a.contains(a.contains(b))))" in src, src
PYEOF

# Wave 5: lexical boundary guard prevents silent token-glue miscompilation (before/after native run).
W5_DIR="$TMP_DIR/w5_glue"
mkdir -p "$W5_DIR/src"
wf > "$W5_DIR/pion.toml" <<'EOF'
[package]
name = "w5_glue"
version = "0.1.0"
EOF
wf > "$W5_DIR/src/main.pion" <<'EOF'
pub fn f1(x : Bool, returnx : Bool) -> Bool {
  let _ = returnx
  return!!x
}

pub fn f2(x : Bool, returnx : Bool) -> Bool {
  let _ = returnx
  return!x == false
}

pub fn f3(s : String, returns : String) -> Bool {
  let _ = returns
  return"a" == s.slice(0, 1)
}

pub fn f4(a : Int, b : Int) -> Bool {
  return!(a < b) == false
}

pub fn main(world : World) -> Int {
  let ok = f1(true, false) && f2(true, false) && f3("a", "b") && f4(1, 2)
  io_println(world, ok.to_string())
  if ok { 0 } else { 1 }
}
EOF
W5_BEFORE="$("$PIONC" run "$W5_DIR")"
[ "$W5_BEFORE" = "true" ] || { echo "FAIL: W5 before expected true, got '$W5_BEFORE'" >&2; exit 1; }
W5_F1="$("$PIONC" lint --fix --json "$W5_DIR")"
W5_F2="$("$PIONC" lint --fix --json "$W5_DIR")"
python3 -S - "$W5_F1" "$W5_F2" <<'PYEOF'
import json, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert f1.get("ok") is True and f1.get("fixed", 0) >= 4 and f1.get("diagnostics") == [], f"W5 f1 unexpected: {f1}"
assert f2.get("ok") is True and f2.get("fixed") == 0 and f2.get("diagnostics") == [], f"W5 f2 not idempotent: {f2}"
PYEOF
W5_AFTER="$("$PIONC" run "$W5_DIR")"
[ "$W5_AFTER" = "true" ] || { echo "FAIL: W5 after expected true, got '$W5_AFTER'" >&2; exit 1; }

# Wave 6: native compile+run equivalence for Map snapshot safety & `if let ... = { opt } { ... } else {}`.
W6_DIR="$TMP_DIR/w6_snap"
mkdir -p "$W6_DIR/src"
wf > "$W6_DIR/pion.toml" <<'EOF'
[package]
name = "w6_snap"
version = "0.1.0"
EOF
wf > "$W6_DIR/src/main.pion" <<'EOF'
#thread_local
let STORE : Map[String, Int] = Map([])
#thread_local
let KEY : String = put()

fn put() -> String {
  STORE.set("k", 1)
  "k"
}

fn insert_no_mut(m : Map[String, Int]) -> String {
  m.set("k", 1)
  "k"
}

pub fn check_empty_else(world : World, opt : Option[Int]) -> Unit {
  if let Some(_) = { opt } {
    io_println(world, "then")
  } else {}
  {
    io_println(world, "after")
  }
}

pub fn main(world : World) -> Int {
  let m1 : Map[String, Int] = Map([])
  let r1 = m1.keys().contains(insert_no_mut(m1))
  let m2 : Map[String, Int] = Map([])
  let r2 = m2.keys().index_of(insert_no_mut(m2)).is_some()
  let r3 = STORE.keys().contains(KEY)
  io_println(world, r1.to_string() + "," + r2.to_string() + "," + r3.to_string())
  check_empty_else(world, Some(1))
  0
}
EOF
W6_BEFORE="$("$PIONC" run "$W6_DIR")"
W6_WANT="false,false,false
then
after"
[ "$W6_BEFORE" = "$W6_WANT" ] || { echo "FAIL: W6 before mismatch: '$W6_BEFORE'" >&2; exit 1; }
set +e
W6_F1="$("$PIONC" lint --fix --json "$W6_DIR")"
W6_RC1=$?
W6_F2="$("$PIONC" lint --fix --json "$W6_DIR")"
W6_RC2=$?
set -e
[ "$W6_RC1" -eq 1 ] || { echo "FAIL: W6 f1 expected rc 1 (diag-only map snapshot remaining), got $W6_RC1: $W6_F1" >&2; exit 1; }
[ "$W6_RC2" -eq 1 ] || { echo "FAIL: W6 f2 expected rc 1 (diag-only map snapshot remaining), got $W6_RC2: $W6_F2" >&2; exit 1; }
python3 -S - "$W6_F1" "$W6_F2" "$W6_DIR/src/main.pion" <<'PYEOF'
import json, pathlib, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert f1.get("fixed", 0) >= 2, f"W6 f1 expected fixes (empty else + index_of): {f1}"
assert f2.get("fixed") == 0, f"W6 f2 must stop with 0 further fixes: {f2}"
rem = f2.get("diagnostics", [])
assert len(rem) == 3 and all(d.get("code") == "L_MAP_KEYS_LENGTH" and not d.get("edits") for d in rem), f"W6 unexpected remaining diags: {rem}"
src = pathlib.Path(sys.argv[3]).read_text()
assert "m1.keys().contains(insert_no_mut(m1))" in src, src
assert "m2.keys().contains(insert_no_mut(m2))" in src, src
assert "STORE.keys().contains(KEY)" in src, src
assert "else {}" not in src, src
PYEOF
W6_AFTER="$("$PIONC" run "$W6_DIR")"
[ "$W6_AFTER" = "$W6_WANT" ] || { echo "FAIL: W6 after mismatch: '$W6_AFTER'" >&2; exit 1; }

# Wave 7: `SFor` body `let D` must not leak into `step` (lazy `#thread_local D` stays untouched).
W7_DIR="$TMP_DIR/w7_sfor"
mkdir -p "$W7_DIR/src"
wf > "$W7_DIR/pion.toml" <<'EOF'
[package]
name = "w7_sfor"
version = "0.1.0"
EOF
wf > "$W7_DIR/src/main.pion" <<'EOF'
#thread_local
let LOG : Array[Int] = []
fn load() -> Int {
  LOG.push(9)
  8
}
#thread_local
let D : Int = load()

pub fn main(w : World) -> Int {
  for i = 0; i < 1; i = match Some(1) { Some(v) => v, None => D } {
    let D = 7
    io_println(w, D.to_string())
  }
  io_println(w, LOG.length().to_string())
  0
}
EOF
W7_WANT="7
0"
W7_BEFORE="$("$PIONC" run "$W7_DIR")"
[ "$W7_BEFORE" = "$W7_WANT" ] || { echo "FAIL: W7 before mismatch: '$W7_BEFORE'" >&2; exit 1; }
W7_FIX="$("$PIONC" lint --fix --json "$W7_DIR")"
python3 -S - "$W7_FIX" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d.get("ok") is True and d.get("fixed") == 0 and d.get("diagnostics") == [], f"W7 unexpected lint result: {d}"
PYEOF
W7_AFTER="$("$PIONC" run "$W7_DIR")"
[ "$W7_AFTER" = "$W7_WANT" ] || { echo "FAIL: W7 after mismatch: '$W7_AFTER'" >&2; exit 1; }

# Wave 8: `SFor` step slot must never expand multi-statement edits or roll back valid fixes.
W8_DIR="$TMP_DIR/w8_for_step"
mkdir -p "$W8_DIR/src"
wf > "$W8_DIR/pion.toml" <<'EOF'
[package]
name = "w8_for_step"
version = "0.1.0"
EOF
wf > "$W8_DIR/src/main.pion" <<'EOF'
pub fn step_sb(sb : StringBuilder) -> Unit {
  for i = 0; i < 1;
    sb.write_string("a" + "b")
  {
    let _ = i
    break
  }
}

pub fn good(x : Bool) -> Bool {
  !!x
}
EOF
set +e
W8_F1="$("$PIONC" lint --fix --json "$W8_DIR")"
W8_RC1=$?
W8_F2="$("$PIONC" lint --fix --json "$W8_DIR")"
W8_RC2=$?
set -e
[ "$W8_RC1" -eq 1 ] || { echo "FAIL: W8 f1 expected rc 1 (diag-only step sb remaining), got $W8_RC1: $W8_F1" >&2; exit 1; }
[ "$W8_RC2" -eq 1 ] || { echo "FAIL: W8 f2 expected rc 1 (diag-only step sb remaining), got $W8_RC2: $W8_F2" >&2; exit 1; }
"$PIONC" check "$W8_DIR" >/dev/null
python3 -S - "$W8_F1" "$W8_F2" "$W8_DIR/src/main.pion" <<'PYEOF'
import json, pathlib, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert f1.get("fixed") == 1, f"W8 f1 expected exactly 1 fix (good !!x), got {f1}"
assert f2.get("fixed") == 0, f"W8 f2 expected 0 fixes, got {f2}"
rem = f2.get("diagnostics", [])
assert len(rem) == 1 and rem[0].get("code") == "L_SB_WRITE_ALLOC" and not rem[0].get("edits"), f"W8 unexpected remaining diags: {rem}"
src = pathlib.Path(sys.argv[3]).read_text()
assert "sb.write_string(\"a\" + \"b\")" in src, src
assert "!!x" not in src and "  x\n" in src, src
PYEOF

# Fixes keep what a program does: a `match` keeps the `Strong` it matched to the end of its
# statement, a fix never joins two statements of a line into one, and the calls a fix writes
# (`sb.write_bytes(bs)`) or advises (`arr.contains(target)`) leave their argument uniquely owned
# for a later `spawn` + `move`. The program prints the same before and after `--fix`, in dev and
# `--release` builds, and a second `--fix` changes nothing.
KEEP_DIR="$TMP_DIR/keep_fix"
mkdir -p "$KEEP_DIR/src"
wf > "$KEEP_DIR/pion.toml" <<'EOF'
[package]
name = "keep_fix"
version = "0.1.0"
EOF
wf > "$KEEP_DIR/src/main.pion" <<'EOF'
fn tf(x : Bool) -> String {
  if x { "T" } else { "F" }
}

fn both(a : Bool, b : Bool) -> Bool {
  a && b
}

fn mk_map() -> (Map[Int, Strong[Int]], Weak[Int]) {
  let s = Strong::new(5)
  let w = s.downgrade()
  let m : Map[Int, Strong[Int]] = Map([])
  m.set(1, s)
  (m, w)
}

fn off(m : Map[Int, Strong[Int]], k : Weak[Int]) -> Bool {
  m.clear()
  k.is_alive()
}

fn pred_arg() -> Bool {
  let (m, k) = mk_map()
  both(match m.get(1) { Some(_) => true, None => false }, off(m, k))
}

fn pred_and() -> Bool {
  let (m, k) = mk_map()
  match m.get(1) { Some(_) => true, None => false } && off(m, k)
}

fn unwrap_and() -> Bool {
  let (m, k) = mk_map()
  let d = Strong::new(0)
  (match m.get(1) { Some(v) => v, None => d }).get() == 5 && off(m, k)
}

fn mk(xs : Array[Int]) -> (Bool) -> Bool {
  fn(b : Bool) -> Bool {
    xs.push(1)
    !b
  }
}

fn call_if(x : Int, xs : Array[Int]) -> Bool { mk(xs) if x > 1 { true } else { false } }

fn call_cmp(x : Int, xs : Array[Int]) -> Bool { mk(xs) true == (x > 1) }

fn guard_if(n : Int) -> Bool { if n > 9 { return false } if n > 3 { true } else { false } }

fn loop_paren(src : Array[Int], dst : Array[Int], ys : Array[Int]) -> Int { for x in src { dst.push(x) } (ys).length() }

fn loop_neg(src : Array[Int], dst : Array[Int]) -> Int { for x in src { dst.push(x) } -1 }

fn loop_both(src : Array[Int], dst : Array[Int], b : Bool) -> Bool { for x in src { dst.push(x) } true == (b) }

fn send_bytes(w : World) -> Int {
  let sb = StringBuilder::new()
  let bs = Bytes::new(4)
  sb.write_string(bs.to_string())
  scope(w, fn(s) { spawn(s, fn() { ignore(move bs) }) })
  sb.length()
}

fn send_target(w : World, arr : Array[Bytes]) -> Bool {
  let target = Bytes::new(2)
  let found = arr.contains(target)
  scope(w, fn(s) { spawn(s, fn() { ignore(move target) }) })
  found
}

pub fn main(w : World) -> Unit {
  io_println(w, tf(pred_arg()) + tf(pred_and()) + tf(unwrap_and()))
  let xs = [0]
  io_println(w, call_if(5, xs).to_string() + " " + call_cmp(5, xs).to_string() + " " + xs.length().to_string())
  io_println(w, guard_if(5).to_string() + guard_if(10).to_string() + guard_if(1).to_string())
  let dst : Array[Int] = []
  io_println(w, loop_paren([1, 2], dst, [7]).to_string() + " " + loop_neg([1], dst).to_string() + " " + loop_both([3], dst, true).to_string() + " " + dst.length().to_string())
  io_println(w, send_bytes(w).to_string() + " " + send_target(w, [Bytes::new(2)]).to_string())
}
EOF
KEEP_WANT="TTT
true true 1
truefalsefalse
1 -1 true 4
4 true"
for KEEP_MODE in dev release; do
  if [ "$KEEP_MODE" = release ]; then KEEP_RUN="$("$PIONC" run --release "$KEEP_DIR")"; else KEEP_RUN="$("$PIONC" run "$KEEP_DIR")"; fi
  [ "$KEEP_RUN" = "$KEEP_WANT" ] || { echo "FAIL: keep_fix $KEEP_MODE before --fix: '$KEEP_RUN'" >&2; exit 1; }
done
KEEP_FIX1="$("$PIONC" lint --fix --json "$KEEP_DIR")"
KEEP_FIX2="$("$PIONC" lint --fix --json "$KEEP_DIR")"
python3 -S - "$KEEP_FIX1" "$KEEP_FIX2" "$KEEP_DIR/src/main.pion" <<'PYEOF'
import json, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert f1.get("ok") is True and f1.get("fixed", 0) >= 8 and f1.get("diagnostics") == [], f"keep_fix: unexpected first --fix: {f1}"
assert f2.get("ok") is True and f2.get("fixed") == 0 and f2.get("files") == [], f"keep_fix: second --fix changed something: {f2}"
src = open(sys.argv[3]).read()
for line in [
    "  both(match m.get(1) { Some(_) => true, None => false }, off(m, k))",
    "  match m.get(1) { Some(_) => true, None => false } && off(m, k)",
    "  (match m.get(1) { Some(v) => v, None => d }).get() == 5 && off(m, k)",
    "fn call_if(x : Int, xs : Array[Int]) -> Bool { mk(xs) ; (x > 1) }",
    "fn call_cmp(x : Int, xs : Array[Int]) -> Bool { mk(xs) ; (x > 1) }",
    "fn guard_if(n : Int) -> Bool { if n > 9 { return false } ; (n > 3) }",
    "fn loop_paren(src : Array[Int], dst : Array[Int], ys : Array[Int]) -> Int { dst.extend(src); (ys).length() }",
    "fn loop_neg(src : Array[Int], dst : Array[Int]) -> Int { dst.extend(src); -1 }",
    "fn loop_both(src : Array[Int], dst : Array[Int], b : Bool) -> Bool { dst.extend(src); (b) }",
    "  sb.write_bytes(bs)",
]:
    assert line in src.split("\n"), f"keep_fix: missing line after --fix: {line!r}\n{src}"
PYEOF
for KEEP_MODE in dev release; do
  if [ "$KEEP_MODE" = release ]; then KEEP_RUN="$("$PIONC" run --release "$KEEP_DIR")"; else KEEP_RUN="$("$PIONC" run "$KEEP_DIR")"; fi
  [ "$KEEP_RUN" = "$KEEP_WANT" ] || { echo "FAIL: keep_fix $KEEP_MODE after --fix: '$KEEP_RUN'" >&2; exit 1; }
done

# `[targets]`: a helper of files compiled for some targets only serves files compiled with it, and a
# cluster takes functions of files of the same targets: `is_kw` of a native file is no helper for
# `main.pion`, and the 3 native functions cluster without `main.pion`'s. Every target still checks.
DLPT_DIR="$TMP_DIR/dup_pred_targets"
mkdir -p "$DLPT_DIR/src"
wf > "$DLPT_DIR/pion.toml" <<'EOF'
[package]
name = "dup_pred_targets"
version = "0.1.0"

[targets]
"src/native.pion" = ["native"]
"src/native2.pion" = ["native"]
"src/wasm.pion" = ["wasm32"]
EOF
wf > "$DLPT_DIR/src/main.pion" <<'EOF'
pub fn classify(s : String) -> Int {
  if s == "fn" || s == "let" || s == "if" || s == "else" || s == "for" || s == "while" { 1 } else { 0 }
}

pub fn m1(s : String) -> Int {
  if s == "a" || s == "b" || s == "c" || s == "d" || s == "e" || s == "f" { 1 } else { 0 }
}
EOF
wf > "$DLPT_DIR/src/native.pion" <<'EOF'
pub fn is_kw(s : String) -> Bool {
  s == "fn" || s == "let" || s == "if" || s == "else" || s == "for" || s == "while"
}

pub fn n1(s : String) -> Int {
  if s == "a" || s == "b" || s == "c" || s == "d" || s == "e" || s == "f" { 2 } else { 0 }
}
EOF
wf > "$DLPT_DIR/src/native2.pion" <<'EOF'
pub fn n2(s : String) -> Int {
  if s == "a" || s == "b" || s == "c" || s == "d" || s == "e" || s == "f" { 3 } else { 0 }
}

pub fn n3(s : String) -> Int {
  if s == "a" || s == "b" || s == "c" || s == "d" || s == "e" || s == "f" { 4 } else { 0 }
}
EOF
wf > "$DLPT_DIR/src/wasm.pion" <<'EOF'
pub fn w1(s : String) -> Int {
  if s == "fn" || s == "let" || s == "if" || s == "else" || s == "for" || s == "while" { 5 } else { 0 }
}
EOF
"$PIONC" check "$DLPT_DIR" >/dev/null
"$PIONC" check --target wasm32 "$DLPT_DIR" >/dev/null
set +e
DLPT_NATIVE="$("$PIONC" lint --json "$DLPT_DIR")"
DLPT_WASM="$("$PIONC" lint --target wasm32 --json "$DLPT_DIR")"
set -e
python3 -S - "$DLPT_NATIVE" "$DLPT_WASM" <<'PYEOF'
import json, os, sys
def hits(text):
    d = json.loads(text)
    assert isinstance(d.get("diagnostics"), list), f"dup_pred_targets: no diagnostics: {d}"
    assert not [x for x in d["diagnostics"] if str(x.get("code", "")).startswith("E_")], f"dup_pred_targets: E_*: {d}"
    return sorted((os.path.basename(x["file"]), x["line"]) for x in d["diagnostics"] if x.get("code") == "L_DUP_LITERAL_PREDICATE")
native, wasm = hits(sys.argv[1]), hits(sys.argv[2])
assert native == [("native.pion", 6), ("native2.pion", 2), ("native2.pion", 6)], f"dup_pred_targets native: {native}"
assert wasm == [], f"dup_pred_targets wasm32: {wasm}"
PYEOF

# A file with no `import` takes the one `L_IMPLICIT_IMPORT` adds after its line-1 shebang and its
# `#![...]` attributes, never above them.
SHB_DEP="$TMP_DIR/shb_dep"
SHB_DIR="$TMP_DIR/shb_app"
mkdir -p "$SHB_DEP/src" "$SHB_DIR/src"
wf > "$SHB_DEP/pion.toml" <<'EOF'
[package]
name = "shb_dep"
version = "0.1.0"
EOF
wf > "$SHB_DEP/src/lib.pion" <<'EOF'
pub fn add(a : Int, b : Int) -> Int {
  a + b
}
EOF
wf > "$SHB_DIR/pion.toml" <<'EOF'
[package]
name = "shb_app"
version = "0.1.0"

[dependencies]
shb_dep = { path = "../shb_dep" }
EOF
wf > "$SHB_DIR/src/a.pion" <<'EOF'
import "shb_dep"

pub fn fa() -> Int {
  shb_dep::add(1, 2)
}
EOF
wf > "$SHB_DIR/src/s.pion" <<'EOF'
#!/usr/bin/env pionc run
pub fn fs() -> Int {
  shb_dep::add(2, 3)
}
EOF
wf > "$SHB_DIR/src/t.pion" <<'EOF'
#!/usr/bin/env pionc run
#![no_io]
pub fn ft() -> Int {
  shb_dep::add(3, 4)
}
EOF
SHB_FIX1="$("$PIONC" lint --fix --json "$SHB_DIR")"
SHB_FIX2="$("$PIONC" lint --fix --json "$SHB_DIR")"
"$PIONC" check "$SHB_DIR" >/dev/null
python3 -S - "$SHB_FIX1" "$SHB_FIX2" "$SHB_DIR/src" <<'PYEOF'
import json, os, sys
f1, f2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert f1.get("ok") is True and f1.get("fixed") == 2, f"shebang: unexpected first --fix: {f1}"
assert f2.get("ok") is True and f2.get("fixed") == 0, f"shebang: second --fix changed something: {f2}"
want = {
    "s.pion": ["#!/usr/bin/env pionc run", "import \"shb_dep\"", "pub fn fs() -> Int {"],
    "t.pion": ["#!/usr/bin/env pionc run", "#![no_io]", "import \"shb_dep\"", "pub fn ft() -> Int {"],
}
for name, head in want.items():
    lines = open(os.path.join(sys.argv[3], name)).read().split("\n")
    assert lines[:len(head)] == head, f"shebang: {name} begins {lines[:len(head)]}"
PYEOF

echo "[PASS] pionc_lint fixes keep behavior (Strong release point, statement seams, unique arguments), [targets] helpers, shebang imports"

echo "[PASS] pionc_lint E2E: single-file, 2-round --fix + idempotency, fmt-clean, E_* fail-fast, workspace/dep isolation, *_test.pion, [targets], 10000-line, symlink guards, alternating alias, rollback, prod/test isolation, cross-target safety, read-only pion.lock, CLI guards, examples/, benchmarks/, dogfood, debug_assert side-effect gate, antifootgun rules, wave1-wave9 idiom/scope/fix-safety rules, opt-in diagnostic-only L_DEBUG_ASSERT_IN_TEST"
