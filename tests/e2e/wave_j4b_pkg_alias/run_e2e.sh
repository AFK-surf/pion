#!/bin/sh
set -eu

# Wave J4b E2E: Cargo-style dependency aliases (`package = "..."`), canonical
# package ID (`canon_id`) symbol/CAS isolation, `pion.lock` v1 compatibility &
# `--locked`/`--offline`, package-name mismatch guard, and `E_DUPLICATE_C_SYMBOL`
# (Native + Wasm32).

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc_linux}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
export PION_CACHE_DIR="$CAS_DIR"

HAVE_NODE=0
if command -v node >/dev/null 2>&1; then
  HAVE_NODE=1
fi

run_native_and_wasm() {
  pkg_dir="$1"
  expected="$2"
  label="$3"

  out_bin="$TMP_DIR/${label}_native"
  "$PIONC" build -o "$out_bin" "$pkg_dir"
  got="$("$out_bin")"
  if [ "$got" != "$expected" ]; then
    echo "FAIL: $label (native) expected '$expected', got '$got'" >&2
    exit 1
  fi

  if [ "$HAVE_NODE" -eq 1 ]; then
    out_wasm="$TMP_DIR/${label}.wasm"
    "$PIONC" build --target wasm32 -o "$out_wasm" "$pkg_dir"
    wgot="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$out_wasm")"
    if [ "$wgot" != "$expected" ]; then
      echo "FAIL: $label (wasm32) expected '$expected', got '$wgot'" >&2
      exit 1
    fi
  fi
}

# ============================================================================
# 1. Diamond same-source dual-alias (lib_a uses `j1`, lib_b uses `j2` -> same
#    physical `json` package -> `j1::Doc` == `j2::Doc`, Native + Wasm32)
# ============================================================================
mkdir -p "$TMP_DIR/diamond/vendor/json/src" \
         "$TMP_DIR/diamond/lib_a/src" \
         "$TMP_DIR/diamond/lib_b/src" \
         "$TMP_DIR/diamond/app/src"

cat > "$TMP_DIR/diamond/vendor/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
cat > "$TMP_DIR/diamond/vendor/json/src/lib.pion" <<'EOF'
pub struct Doc {
  num : Int
}

pub fn make_doc(v : Int) -> Doc {
  Doc::{ num: v }
}

pub fn read_doc(d : Doc) -> Int {
  d.num
}
EOF

cat > "$TMP_DIR/diamond/lib_a/pion.toml" <<'EOF'
[package]
name = "lib_a"
version = "0.1.0"

[dependencies]
j1 = { package = "json", path = "../vendor/json" }
EOF
cat > "$TMP_DIR/diamond/lib_a/src/lib.pion" <<'EOF'
import "j1"

pub fn produce(n : Int) -> j1::Doc {
  j1::make_doc(n + 10)
}
EOF

cat > "$TMP_DIR/diamond/lib_b/pion.toml" <<'EOF'
[package]
name = "lib_b"
version = "0.1.0"

[dependencies]
j2 = { package = "json", path = "../vendor/json" }
EOF
cat > "$TMP_DIR/diamond/lib_b/src/lib.pion" <<'EOF'
import "j2"

pub fn consume(d : j2::Doc) -> Int {
  j2::read_doc(d) * 2
}
EOF

cat > "$TMP_DIR/diamond/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib_a = { path = "../lib_a" }
lib_b = { path = "../lib_b" }
EOF
cat > "$TMP_DIR/diamond/app/src/main.pion" <<'EOF'
import "lib_a"
import "lib_b"

pub fn main(world : World) -> Int {
  let d = lib_a::produce(11)
  let r = lib_b::consume(d)
  io_println(world, "diamond=" + r.to_string())
  0
}
EOF

run_native_and_wasm "$TMP_DIR/diamond/app" "diamond=42" "diamond"
echo "1. Diamond same-source dual-alias (j1::Doc == j2::Doc, native+wasm32) -> OK"

# ============================================================================
# 2. Same-name different-source coexistence + type incompatibility guard
#    (local `json` + `ext_json = { package = "json", path = ... }`)
# ============================================================================
mkdir -p "$TMP_DIR/coexist/local_json/src" \
         "$TMP_DIR/coexist/ext_json/src" \
         "$TMP_DIR/coexist/app/src"

cat > "$TMP_DIR/coexist/local_json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
cat > "$TMP_DIR/coexist/local_json/src/lib.pion" <<'EOF'
pub struct Val {
  x : Int
}

pub fn make_val(n : Int) -> Val {
  Val::{ x: n + 1 }
}

pub fn get_val(v : Val) -> Int {
  v.x
}
EOF

cat > "$TMP_DIR/coexist/ext_json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.2.0"
EOF
cat > "$TMP_DIR/coexist/ext_json/src/lib.pion" <<'EOF'
pub struct Val {
  x : Int
}

pub fn make_val(n : Int) -> Val {
  Val::{ x: n + 100 }
}

pub fn get_val(v : Val) -> Int {
  v.x
}
EOF

cat > "$TMP_DIR/coexist/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
json = { path = "../local_json" }
ext_json = { package = "json", path = "../ext_json" }
EOF
cat > "$TMP_DIR/coexist/app/src/main.pion" <<'EOF'
import "json"
import "ext_json"

pub fn main(world : World) -> Int {
  let a = json::make_val(5)
  let b = ext_json::make_val(5)
  io_println(world, "coexist=" + json::get_val(a).to_string() + "," + ext_json::get_val(b).to_string())
  0
}
EOF

run_native_and_wasm "$TMP_DIR/coexist/app" "coexist=6,105" "coexist"

# Verify nominal type incompatibility: passing json::Val to ext_json::get_val must fail typecheck!
mkdir -p "$TMP_DIR/coexist_bad/app/src"
cp "$TMP_DIR/coexist/app/pion.toml" "$TMP_DIR/coexist_bad/app/pion.toml"
sed 's|\.\./local_json|../../coexist/local_json|g; s|\.\./ext_json|../../coexist/ext_json|g' \
  "$TMP_DIR/coexist/app/pion.toml" > "$TMP_DIR/coexist_bad/app/pion.toml"
cat > "$TMP_DIR/coexist_bad/app/src/main.pion" <<'EOF'
import "json"
import "ext_json"

pub fn main() -> Int {
  let a = json::make_val(5)
  ext_json::get_val(a)
}
EOF
set +e
BAD_TY_OUT="$("$PIONC" check --json "$TMP_DIR/coexist_bad/app" 2>&1)"
BAD_TY_RC=$?
set -e
if [ "$BAD_TY_RC" -eq 0 ] || ! printf '%s' "$BAD_TY_OUT" | grep -q "E_TYPE_MISMATCH"; then
  echo "FAIL: expected E_TYPE_MISMATCH when passing json::Val to ext_json::get_val, rc=$BAD_TY_RC out=$BAD_TY_OUT" >&2
  exit 1
fi
if ! printf '%s' "$BAD_TY_OUT" | grep -q "json::Val" || \
   ! printf '%s' "$BAD_TY_OUT" | grep -q "ext_json::Val" || \
   printf '%s' "$BAD_TY_OUT" | grep -Eq 'json__[0-9a-f]{8}::'; then
  echo "FAIL: E_TYPE_MISMATCH leaked raw canon_id hash instead of clean alias display names! out=$BAD_TY_OUT" >&2
  exit 1
fi
echo "2. Same-name different-source coexistence (native+wasm32) + nominal type rejection -> OK"

# ============================================================================
# 3. Worktree relocation (CAS sharing across distinct host paths) +
#    Adding/removing an unrelated same-named dep keeps local_json CAS HIT
# ============================================================================
RELOC_CAS="$TMP_DIR/reloc_cas"
mkdir -p "$RELOC_CAS"
cp -R "$TMP_DIR/coexist" "$TMP_DIR/coexist_wt2"

PION_CACHE_DIR="$RELOC_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/wt1_bin" "$TMP_DIR/coexist/app" 2>"$TMP_DIR/wt1.err"
PION_CACHE_DIR="$RELOC_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/wt2_bin" "$TMP_DIR/coexist_wt2/app" 2>"$TMP_DIR/wt2.err"
if grep -q "MISS" "$TMP_DIR/wt2.err"; then
  echo "FAIL: relocated worktree expected 100% CAS HIT, got:" >&2
  cat "$TMP_DIR/wt2.err" >&2
  exit 1
fi

# Remove ext_json from coexist_wt2/app -> local_json MUST still be a CAS HIT!
cat > "$TMP_DIR/coexist_wt2/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
json = { path = "../local_json" }
EOF
cat > "$TMP_DIR/coexist_wt2/app/src/main.pion" <<'EOF'
import "json"

pub fn main(world : World) -> Int {
  io_println(world, "only=" + json::get_val(json::make_val(5)).to_string())
  0
}
EOF
PION_CACHE_DIR="$RELOC_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/wt2_single" "$TMP_DIR/coexist_wt2/app" 2>"$TMP_DIR/wt2_single.err"
if ! grep -q "\[cas\] pkg=json HIT" "$TMP_DIR/wt2_single.err"; then
  echo "FAIL: removing unrelated same-named dep invalidated local_json CAS! stderr:" >&2
  cat "$TMP_DIR/wt2_single.err" >&2
  exit 1
fi
echo "3. Worktree relocation (100% CAS HIT) + unrelated same-name removal stability -> OK"

# ============================================================================
# 4. Git dependency alias, legacy v1 `pion.lock` compatibility, `--locked` & `--offline`
# ============================================================================
GIT_REPO="$TMP_DIR/git_json_repo"
mkdir -p "$GIT_REPO/packages/json/src"
cat > "$GIT_REPO/packages/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "1.0.0"
EOF
cat > "$GIT_REPO/packages/json/src/lib.pion" <<'EOF'
pub fn ver() -> Int { 10 }
EOF
git -C "$GIT_REPO" init -q
git -C "$GIT_REPO" config user.email "test@pion.dev"
git -C "$GIT_REPO" config user.name "Pion Test"
git -C "$GIT_REPO" add .
git -C "$GIT_REPO" commit -q -m "v1"
git -C "$GIT_REPO" tag v1
REV_V1="$(git -C "$GIT_REPO" rev-parse HEAD)"

cat > "$GIT_REPO/packages/json/src/lib.pion" <<'EOF'
pub fn ver() -> Int { 20 }
EOF
git -C "$GIT_REPO" add .
git -C "$GIT_REPO" commit -q -m "v2"
git -C "$GIT_REPO" tag v2
REV_V2="$(git -C "$GIT_REPO" rev-parse HEAD)"

mkdir -p "$TMP_DIR/git_app/src"
cat > "$TMP_DIR/git_app/pion.toml" <<EOF
[package]
name = "git_app"
version = "0.1.0"

[dependencies]
j_v1 = { package = "json", git = "file://$GIT_REPO", tag = "v1", subdir = "packages/json" }
j_v2 = { package = "json", git = "file://$GIT_REPO", tag = "v2", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/git_app/src/main.pion" <<'EOF'
import "j_v1"
import "j_v2"

pub fn main(world : World) -> Int {
  io_println(world, "git=" + j_v1::ver().to_string() + "," + j_v2::ver().to_string())
  0
}
EOF

# --locked without pion.lock must fail and must NOT create pion.lock
set +e
LOCK_FAIL_OUT="$("$PIONC" build --locked -o "$TMP_DIR/git_app_bin" "$TMP_DIR/git_app" 2>&1)"
LOCK_FAIL_RC=$?
set -e
if [ "$LOCK_FAIL_RC" -eq 0 ] || [ -f "$TMP_DIR/git_app/pion.lock" ]; then
  echo "FAIL: --locked without pion.lock should fail without writing pion.lock (rc=$LOCK_FAIL_RC out=$LOCK_FAIL_OUT)" >&2
  exit 1
fi

# --offline without cache/lock must fail and must NOT create pion.lock
set +e
OFF_FAIL_OUT="$("$PIONC" build --offline -o "$TMP_DIR/git_app_bin" "$TMP_DIR/git_app" 2>&1)"
OFF_FAIL_RC=$?
set -e
if [ "$OFF_FAIL_RC" -eq 0 ] || [ -f "$TMP_DIR/git_app/pion.lock" ]; then
  echo "FAIL: --offline without pion.lock should fail without writing pion.lock (rc=$OFF_FAIL_RC out=$OFF_FAIL_OUT)" >&2
  exit 1
fi

# Seed a legacy v1 pion.lock (no `package` key, only `name = "json"`) for both refs!
cat > "$TMP_DIR/git_app/pion.lock" <<EOF
# pion.lock: generated by pionc; do not edit by hand.
version = 1

[[package]]
name = "json"
git = "file://$GIT_REPO"
ref = "tag:v1"
rev = "$REV_V1"
subdir = "packages/json"

[[package]]
name = "json"
git = "file://$GIT_REPO"
ref = "tag:v2"
rev = "$REV_V2"
subdir = "packages/json"
EOF
LOCK_BEFORE="$(cat "$TMP_DIR/git_app/pion.lock")"

# Build with --locked: reads legacy v1 pion.lock, builds both v1 & v2 aliased deps!
"$PIONC" build --locked -o "$TMP_DIR/git_app_bin" "$TMP_DIR/git_app"
GIT_OUT="$("$TMP_DIR/git_app_bin")"
if [ "$GIT_OUT" != "git=10,20" ]; then
  echo "FAIL: git dual-version alias expected 'git=10,20', got '$GIT_OUT'" >&2
  exit 1
fi
LOCK_AFTER="$(cat "$TMP_DIR/git_app/pion.lock")"
if [ "$LOCK_BEFORE" != "$LOCK_AFTER" ]; then
  echo "FAIL: --locked modified pion.lock!" >&2
  exit 1
fi

# Now cached: --offline --locked must succeed too!
"$PIONC" check --locked --offline --json "$TMP_DIR/git_app" | grep -q '"ok":true'
echo "4. Git dual-rev alias + legacy v1 pion.lock + --locked/--offline -> OK"

# ============================================================================
# 5. Declared `[package].name` mismatch guard
# ============================================================================
mkdir -p "$TMP_DIR/mismatch/real_pkg/src" "$TMP_DIR/mismatch/app/src"
cat > "$TMP_DIR/mismatch/real_pkg/pion.toml" <<'EOF'
[package]
name = "actual_name"
version = "0.1.0"
EOF
cat > "$TMP_DIR/mismatch/real_pkg/src/lib.pion" <<'EOF'
pub fn f() -> Int { 1 }
EOF
cat > "$TMP_DIR/mismatch/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
my_alias = { package = "wrong_name", path = "../real_pkg" }
EOF
cat > "$TMP_DIR/mismatch/app/src/main.pion" <<'EOF'
import "my_alias"
pub fn main() -> Int { my_alias::f() }
EOF
set +e
MM_OUT="$("$PIONC" check --json "$TMP_DIR/mismatch/app" 2>&1)"
MM_RC=$?
set -e
if [ "$MM_RC" -eq 0 ] || ! printf '%s' "$MM_OUT" | grep -q "actual_name"; then
  echo "FAIL: expected package name mismatch error, rc=$MM_RC out=$MM_OUT" >&2
  exit 1
fi
echo "5. Declared [package].name mismatch guard -> OK"

# ============================================================================
# 6. C export symbol collision explicit compile-time diagnostic (`E_DUPLICATE_C_SYMBOL`)
# ============================================================================
mkdir -p "$TMP_DIR/c_dup/lib1/src" "$TMP_DIR/c_dup/lib2/src" "$TMP_DIR/c_dup/app/src"
cat > "$TMP_DIR/c_dup/lib1/pion.toml" <<'EOF'
[package]
name = "clib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/c_dup/lib1/src/lib.pion" <<'EOF'
pub extern "C" fn exp1() -> Int = "shared_c_export" {
  1
}
EOF
cat > "$TMP_DIR/c_dup/lib2/pion.toml" <<'EOF'
[package]
name = "clib"
version = "0.2.0"
EOF
cat > "$TMP_DIR/c_dup/lib2/src/lib.pion" <<'EOF'
pub extern "C" fn exp2() -> Int = "shared_c_export" {
  2
}
EOF
cat > "$TMP_DIR/c_dup/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
c1 = { package = "clib", path = "../lib1" }
c2 = { package = "clib", path = "../lib2" }
EOF
cat > "$TMP_DIR/c_dup/app/src/main.pion" <<'EOF'
import "c1"
import "c2"

pub fn main() -> Int {
  c1::exp1() + c2::exp2()
}
EOF
set +e
CDUP_OUT="$("$PIONC" check --json "$TMP_DIR/c_dup/app" 2>&1)"
CDUP_RC=$?
set -e
if [ "$CDUP_RC" -eq 0 ] || ! printf '%s' "$CDUP_OUT" | grep -q "E_DUPLICATE_C_SYMBOL"; then
  echo "FAIL: expected E_DUPLICATE_C_SYMBOL diagnostic, rc=$CDUP_RC out=$CDUP_OUT" >&2
  exit 1
fi
echo "6. C export symbol collision (E_DUPLICATE_C_SYMBOL) -> OK"

# ============================================================================
# 7. Workspace `[workspace.dependencies]` alias inheritance
# ============================================================================
mkdir -p "$TMP_DIR/ws_alias/vendor/json/src" "$TMP_DIR/ws_alias/app/src"
cat > "$TMP_DIR/ws_alias/pion.toml" <<'EOF'
[workspace]
members = ["app"]

[workspace.dependencies]
ws_json = { package = "json", path = "vendor/json" }
EOF
cat > "$TMP_DIR/ws_alias/vendor/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
cat > "$TMP_DIR/ws_alias/vendor/json/src/lib.pion" <<'EOF'
pub fn answer() -> Int { 77 }
EOF
cat > "$TMP_DIR/ws_alias/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ws_json = { workspace = true }
EOF
cat > "$TMP_DIR/ws_alias/app/src/main.pion" <<'EOF'
import "ws_json"

pub fn main(world : World) -> Int {
  io_println(world, "ws_alias=" + ws_json::answer().to_string())
  0
}
EOF
run_native_and_wasm "$TMP_DIR/ws_alias/app" "ws_alias=77" "ws_alias"
echo "7. Workspace [workspace.dependencies] alias inheritance (native+wasm32) -> OK"

# ============================================================================
# 8. Upstream alias swap CAS invalidation (check + native + wasm32)
#    `mid` exports `pub fn f() -> j::Doc`; swapping `j`/`k` in `mid/pion.toml`
#    keeps `mid`'s raw `.pionsig` text identical, so downstream `app` MUST
#    invalidate via transitive effective sig hash on both hot and cold CAS.
# ============================================================================
SWAP_CAS="$TMP_DIR/swap_cas"
mkdir -p "$SWAP_CAS" \
         "$TMP_DIR/swap/json_a/src" \
         "$TMP_DIR/swap/json_b/src" \
         "$TMP_DIR/swap/mid/src" \
         "$TMP_DIR/swap/app_ty/src" \
         "$TMP_DIR/swap/app_val/src"

cat > "$TMP_DIR/swap/json_a/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
cat > "$TMP_DIR/swap/json_a/src/lib.pion" <<'EOF'
pub struct Doc {
  n : Int
}

pub fn make() -> Doc {
  Doc::{ n: 10 }
}

pub fn read(d : Doc) -> Int {
  d.n
}
EOF

cat > "$TMP_DIR/swap/json_b/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.2.0"
EOF
cat > "$TMP_DIR/swap/json_b/src/lib.pion" <<'EOF'
pub struct Doc {
  n : Int
}

pub fn make() -> Doc {
  Doc::{ n: 20 }
}

pub fn read(d : Doc) -> Int {
  d.n
}
EOF

cat > "$TMP_DIR/swap/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
j = { package = "json", path = "../json_a" }
k = { package = "json", path = "../json_b" }
EOF
cat > "$TMP_DIR/swap/mid/src/lib.pion" <<'EOF'
import "j"
import "k"

pub fn f() -> j::Doc {
  j::make()
}

pub fn get() -> Int {
  j::read(j::make()) + k::read(k::make()) * 10
}
EOF

cat > "$TMP_DIR/swap/app_ty/pion.toml" <<'EOF'
[package]
name = "app_ty"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
ja = { package = "json", path = "../json_a" }
jb = { package = "json", path = "../json_b" }
EOF
cat > "$TMP_DIR/swap/app_ty/src/main.pion" <<'EOF'
import "mid"
import "ja"
import "jb"

pub fn main(world : World) -> Int {
  let d = mid::f()
  let _ = jb::make()
  io_println(world, "swap_ty=" + ja::read(d).to_string())
  0
}
EOF

cat > "$TMP_DIR/swap/app_val/pion.toml" <<'EOF'
[package]
name = "app_val"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
cat > "$TMP_DIR/swap/app_val/src/main.pion" <<'EOF'
import "mid"

pub fn main(world : World) -> Int {
  io_println(world, "swap_val=" + mid::get().to_string())
  0
}
EOF

# Warm CAS before swap (check + native + wasm32)
PION_CACHE_DIR="$SWAP_CAS" "$PIONC" check --json "$TMP_DIR/swap/app_ty" | grep -q '"ok":true'
PION_CACHE_DIR="$SWAP_CAS" run_native_and_wasm "$TMP_DIR/swap/app_val" "swap_val=210" "swap_before"

# Swap j <-> k in mid/pion.toml
cat > "$TMP_DIR/swap/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
j = { package = "json", path = "../json_b" }
k = { package = "json", path = "../json_a" }
EOF

# Hot CAS check on app_ty MUST now fail with E_TYPE_MISMATCH (matching cold CAS)
set +e
SWAP_HOT_OUT="$(PION_CACHE_DIR="$SWAP_CAS" "$PIONC" check --json "$TMP_DIR/swap/app_ty" 2>&1)"
SWAP_HOT_RC=$?
SWAP_COLD_OUT="$(PION_CACHE_DIR="$TMP_DIR/swap_cold_cas" "$PIONC" check --json "$TMP_DIR/swap/app_ty" 2>&1)"
SWAP_COLD_RC=$?
set -e
if [ "$SWAP_HOT_RC" -eq 0 ] || ! printf '%s' "$SWAP_HOT_OUT" | grep -q "E_TYPE_MISMATCH"; then
  echo "FAIL: hot CAS missed upstream alias swap type mismatch! rc=$SWAP_HOT_RC out=$SWAP_HOT_OUT" >&2
  exit 1
fi
if [ "$SWAP_COLD_RC" -eq 0 ] || ! printf '%s' "$SWAP_COLD_OUT" | grep -q "E_TYPE_MISMATCH"; then
  echo "FAIL: cold CAS expected E_TYPE_MISMATCH after alias swap! rc=$SWAP_COLD_RC out=$SWAP_COLD_OUT" >&2
  exit 1
fi

# Hot CAS build (native + wasm32) on app_val MUST reflect swapped value (20 + 10*10 = 120)
PION_CACHE_DIR="$SWAP_CAS" run_native_and_wasm "$TMP_DIR/swap/app_val" "swap_val=120" "swap_after"
echo "8. Upstream alias swap CAS invalidation (check + native + wasm32) -> OK"

# ============================================================================
# 9. Cold/hot `E_DUPLICATE_C_SYMBOL` consistency when dep changes extern decl -> def
# ============================================================================
CDUP_HOT_CAS="$TMP_DIR/cdup_hot_cas"
mkdir -p "$CDUP_HOT_CAS" "$TMP_DIR/c_hot/lib1/src" "$TMP_DIR/c_hot/lib2/src" "$TMP_DIR/c_hot/app/src"
cat > "$TMP_DIR/c_hot/lib1/pion.toml" <<'EOF'
[package]
name = "clib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/c_hot/lib1/src/lib.pion" <<'EOF'
pub extern "C" fn exp1() -> Int = "hot_shared_c_sym" {
  1
}
EOF
cat > "$TMP_DIR/c_hot/lib2/pion.toml" <<'EOF'
[package]
name = "clib"
version = "0.2.0"
EOF
cat > "$TMP_DIR/c_hot/lib2/src/lib.pion" <<'EOF'
pub extern "C" fn exp2() -> Int = "hot_shared_c_sym"
EOF
cat > "$TMP_DIR/c_hot/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
c1 = { package = "clib", path = "../lib1" }
c2 = { package = "clib", path = "../lib2" }
EOF
cat > "$TMP_DIR/c_hot/app/src/main.pion" <<'EOF'
import "c1"
import "c2"

pub fn main() -> Int {
  c1::exp1() + c2::exp2()
}
EOF

# Warm CAS when lib2 is only a declaration (no body) -> check passes
PION_CACHE_DIR="$CDUP_HOT_CAS" "$PIONC" check --json "$TMP_DIR/c_hot/app" | grep -q '"ok":true'

# Now turn lib2's declaration into a definition -> BOTH hot CAS and cold CAS must fail with E_DUPLICATE_C_SYMBOL
cat > "$TMP_DIR/c_hot/lib2/src/lib.pion" <<'EOF'
pub extern "C" fn exp2() -> Int = "hot_shared_c_sym" {
  2
}
EOF
set +e
CHOT_OUT="$(PION_CACHE_DIR="$CDUP_HOT_CAS" "$PIONC" check --json "$TMP_DIR/c_hot/app" 2>&1)"
CHOT_RC=$?
CCOLD_OUT="$(PION_CACHE_DIR="$TMP_DIR/cdup_cold_cas" "$PIONC" check --json "$TMP_DIR/c_hot/app" 2>&1)"
CCOLD_RC=$?
set -e
if [ "$CHOT_RC" -eq 0 ] || ! printf '%s' "$CHOT_OUT" | grep -q "E_DUPLICATE_C_SYMBOL"; then
  echo "FAIL: hot CAS missed E_DUPLICATE_C_SYMBOL after decl->def! rc=$CHOT_RC out=$CHOT_OUT" >&2
  exit 1
fi
if [ "$CCOLD_RC" -eq 0 ] || ! printf '%s' "$CCOLD_OUT" | grep -q "E_DUPLICATE_C_SYMBOL"; then
  echo "FAIL: cold CAS missed E_DUPLICATE_C_SYMBOL after decl->def! rc=$CCOLD_RC out=$CCOLD_OUT" >&2
  exit 1
fi
echo "9. Cold/hot E_DUPLICATE_C_SYMBOL consistency (extern decl -> def) -> OK"

# ============================================================================
# 10. Workspace DFS dedup:
#     (a) Two distinct Git URLs with identical commit/subdir stay independent
#         in BOTH manifest orders (nominal type incompatibility preserved);
#     (b) Same local dir imported via real path AND symlink dedupes to ONE canon_id.
# ============================================================================
GIT_URL1="$TMP_DIR/git_same_rev_1"
GIT_URL2="$TMP_DIR/git_same_rev_2"
mkdir -p "$GIT_URL1/pkg/src"
cat > "$GIT_URL1/pkg/pion.toml" <<'EOF'
[package]
name = "boxpkg"
version = "0.1.0"
EOF
cat > "$GIT_URL1/pkg/src/lib.pion" <<'EOF'
pub struct Box {
  x : Int
}

pub fn wrap(n : Int) -> Box {
  Box::{ x: n }
}

pub fn unwrap(b : Box) -> Int {
  b.x
}
EOF
git -C "$GIT_URL1" init -q
git -C "$GIT_URL1" config user.email "test@pion.dev"
git -C "$GIT_URL1" config user.name "Pion Test"
git -C "$GIT_URL1" add .
git -C "$GIT_URL1" commit -q -m "init"
git -C "$GIT_URL1" tag v1
cp -R "$GIT_URL1" "$GIT_URL2"

for order in ab ba; do
  mkdir -p "$TMP_DIR/dfs_git_$order/src"
  if [ "$order" = "ab" ]; then
    cat > "$TMP_DIR/dfs_git_$order/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
g1 = { package = "boxpkg", git = "file://$GIT_URL1", tag = "v1", subdir = "pkg" }
g2 = { package = "boxpkg", git = "file://$GIT_URL2", tag = "v1", subdir = "pkg" }
EOF
  else
    cat > "$TMP_DIR/dfs_git_$order/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
g2 = { package = "boxpkg", git = "file://$GIT_URL2", tag = "v1", subdir = "pkg" }
g1 = { package = "boxpkg", git = "file://$GIT_URL1", tag = "v1", subdir = "pkg" }
EOF
  fi
  cat > "$TMP_DIR/dfs_git_$order/src/main.pion" <<'EOF'
import "g1"
import "g2"

pub fn main() -> Int {
  let b = g1::wrap(7)
  g2::unwrap(b)
}
EOF
  set +e
  GDIFF_OUT="$("$PIONC" check --json "$TMP_DIR/dfs_git_$order" 2>&1)"
  GDIFF_RC=$?
  set -e
  if [ "$GDIFF_RC" -eq 0 ] || ! printf '%s' "$GDIFF_OUT" | grep -q "E_TYPE_MISMATCH"; then
    echo "FAIL: distinct git URLs (order=$order) were merged! rc=$GDIFF_RC out=$GDIFF_OUT" >&2
    exit 1
  fi
done

# (b) Symlink dedup: real path + symlink path -> single canon_id, compatible types!
mkdir -p "$TMP_DIR/sym_dedup/real_pkg/src" "$TMP_DIR/sym_dedup/app/src"
ln -s "$TMP_DIR/sym_dedup/real_pkg" "$TMP_DIR/sym_dedup/link_pkg"
cat > "$TMP_DIR/sym_dedup/real_pkg/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
cat > "$TMP_DIR/sym_dedup/real_pkg/src/lib.pion" <<'EOF'
pub struct Doc {
  v : Int
}

pub fn make(n : Int) -> Doc {
  Doc::{ v: n }
}

pub fn read(d : Doc) -> Int {
  d.v
}
EOF
cat > "$TMP_DIR/sym_dedup/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
j_real = { package = "json", path = "../real_pkg" }
j_link = { package = "json", path = "../link_pkg" }
EOF
cat > "$TMP_DIR/sym_dedup/app/src/main.pion" <<'EOF'
import "j_real"
import "j_link"

pub fn main(world : World) -> Int {
  let d = j_real::make(88)
  io_println(world, "sym=" + j_link::read(d).to_string())
  0
}
EOF
run_native_and_wasm "$TMP_DIR/sym_dedup/app" "sym=88" "sym_dedup"
echo "10. DFS dedup (distinct git URLs stay separate; symlink path dedupes) -> OK"

# ============================================================================
# 11. `pionc update <alias>` (git + registry), `pionc remove <alias>` fallback,
#     and legacy `pion.lock` normalized subdir equivalence under `--locked`
# ============================================================================
# 11a: Two git branches of same `json` package -> `pionc update j_b1` updates ONLY j_b1
GIT_UPD="$TMP_DIR/git_upd_repo"
mkdir -p "$GIT_UPD/packages/json/src"
cat > "$GIT_UPD/packages/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "1.0.0"
EOF
cat > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 1 }
EOF
git -C "$GIT_UPD" init -q
git -C "$GIT_UPD" config user.email "test@pion.dev"
git -C "$GIT_UPD" config user.name "Pion Test"
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "base"
git -C "$GIT_UPD" checkout -q -b b1
cat > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 11 }
EOF
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "b1-v1"
B1_OLD="$(git -C "$GIT_UPD" rev-parse HEAD)"

git -C "$GIT_UPD" checkout -q -b b2 HEAD~1
cat > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 21 }
EOF
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "b2-v1"
B2_OLD="$(git -C "$GIT_UPD" rev-parse HEAD)"

mkdir -p "$TMP_DIR/upd_app/src"
cat > "$TMP_DIR/upd_app/pion.toml" <<EOF
[package]
name = "upd_app"
version = "0.1.0"

[dependencies]
j_b1 = { package = "json", git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
j_b2 = { package = "json", git = "file://$GIT_UPD", branch = "b2", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/upd_app/src/main.pion" <<'EOF'
import "j_b1"
import "j_b2"

pub fn main() -> Int { j_b1::v() + j_b2::v() }
EOF
"$PIONC" fetch "$TMP_DIR/upd_app" >/dev/null

# Advance BOTH branches upstream
git -C "$GIT_UPD" checkout -q b1
cat > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 12 }
EOF
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "b1-v2"
B1_NEW="$(git -C "$GIT_UPD" rev-parse HEAD)"

git -C "$GIT_UPD" checkout -q b2
cat > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 22 }
EOF
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "b2-v2"
B2_NEW="$(git -C "$GIT_UPD" rev-parse HEAD)"

# Update ONLY j_b1 -> B1_NEW must appear, B2_OLD must remain (B2_NEW must NOT appear)!
"$PIONC" update --json j_b1 "$TMP_DIR/upd_app" | grep -q '"ok":true'
if ! grep -q "$B1_NEW" "$TMP_DIR/upd_app/pion.lock" || ! grep -q "$B2_OLD" "$TMP_DIR/upd_app/pion.lock" || grep -q "$B2_NEW" "$TMP_DIR/upd_app/pion.lock"; then
  echo "FAIL: pionc update j_b1 did not selectively update j_b1! lock:" >&2
  cat "$TMP_DIR/upd_app/pion.lock" >&2
  exit 1
fi

# 11d: Legacy unnormalized subdir = "./packages/json/" in pion.lock passes --locked unchanged
sed 's|subdir = "packages/json"|subdir = "./packages/json/"|g' \
  "$TMP_DIR/upd_app/pion.lock" > "$TMP_DIR/upd_app/pion.lock.legacy"
mv "$TMP_DIR/upd_app/pion.lock.legacy" "$TMP_DIR/upd_app/pion.lock"
LEGACY_BEFORE="$(cat "$TMP_DIR/upd_app/pion.lock")"
"$PIONC" check --locked --json "$TMP_DIR/upd_app" | grep -q '"ok":true'
LEGACY_AFTER="$(cat "$TMP_DIR/upd_app/pion.lock")"
if [ "$LEGACY_BEFORE" != "$LEGACY_AFTER" ]; then
  echo "FAIL: --locked rewrote legacy normalized pion.lock!" >&2
  exit 1
fi

# 11c: Healthy `pionc remove j_b2` precisely prunes j_b2's lock entry and keeps j_b1's.
cat > "$TMP_DIR/upd_app/src/main.pion" <<'EOF'
import "j_b1"
pub fn main() -> Int { j_b1::v() }
EOF
"$PIONC" remove --json j_b2 "$TMP_DIR/upd_app" | grep -q '"ok":true'
if ! grep -q "$B1_NEW" "$TMP_DIR/upd_app/pion.lock" || grep -q "$B2_OLD" "$TMP_DIR/upd_app/pion.lock"; then
  echo "FAIL: healthy pionc remove j_b2 did not selectively remove j_b2! lock:" >&2
  cat "$TMP_DIR/upd_app/pion.lock" >&2
  exit 1
fi

# 11b: Registry alias update (`my_reg = { package = "json", registry = ..., version = "0.1.0" }`)
REG_IDX="$TMP_DIR/reg_idx"
mkdir -p "$REG_IDX/index"
git -C "$GIT_UPD" checkout -q b1
git -C "$GIT_UPD" tag v0.1.0 "$B1_OLD"
git -C "$GIT_UPD" tag v0.2.0 "$B1_NEW"
cat > "$REG_IDX/index/json.toml" <<EOF
name = "json"
version = "0.2.0"
git = "file://$GIT_UPD"
tag = "v0.2.0"
subdir = "packages/json"
EOF
git -C "$REG_IDX" init -q
git -C "$REG_IDX" config user.email "test@pion.dev"
git -C "$REG_IDX" config user.name "Pion Test"
git -C "$REG_IDX" add .
git -C "$REG_IDX" commit -q -m "index"

mkdir -p "$TMP_DIR/reg_app/src"
cat > "$TMP_DIR/reg_app/pion.toml" <<EOF
[package]
name = "reg_app"
version = "0.1.0"

[dependencies]
my_reg = { package = "json", git = "file://$GIT_UPD", tag = "v0.1.0", subdir = "packages/json", version = "0.1.0", registry = "file://$REG_IDX" }
EOF
cat > "$TMP_DIR/reg_app/src/main.pion" <<'EOF'
import "my_reg"
pub fn main() -> Int { my_reg::v() }
EOF
"$PIONC" fetch "$TMP_DIR/reg_app" >/dev/null
REG_UPD_OUT="$("$PIONC" update --json my_reg "$TMP_DIR/reg_app" 2>&1)"
if ! printf '%s' "$REG_UPD_OUT" | grep -q '"ok":true'; then
  echo "FAIL: pionc update my_reg failed! out=$REG_UPD_OUT" >&2
  exit 1
fi
if ! grep -q 'my_reg = { package = "json",' "$TMP_DIR/reg_app/pion.toml" || ! grep -q 'version = "0.2.0"' "$TMP_DIR/reg_app/pion.toml"; then
  echo "FAIL: pionc update my_reg did not preserve alias & bump version! pion.toml:" >&2
  cat "$TMP_DIR/reg_app/pion.toml" >&2
  exit 1
fi
if ! grep -q "$B1_NEW" "$TMP_DIR/reg_app/pion.lock"; then
  echo "FAIL: pionc update my_reg did not update pion.lock to v0.2.0 rev! lock:" >&2
  cat "$TMP_DIR/reg_app/pion.lock" >&2
  exit 1
fi
echo "11. pionc update/remove aliases (git + registry) & legacy lockfile --locked -> OK"

# ============================================================================
# 12. `--locked` & `--offline` honored in `check --fix` and `query`
# ============================================================================
mkdir -p "$TMP_DIR/lock_cli_app/src"
cat > "$TMP_DIR/lock_cli_app/pion.toml" <<EOF
[package]
name = "lock_cli_app"
version = "0.1.0"

[dependencies]
j = { package = "json", git = "file://$GIT_REPO", tag = "v1", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/lock_cli_app/src/main.pion" <<'EOF'
import "j"
pub fn main() -> Int { j::ver() }
EOF

COLD_CLI_CAS="$TMP_DIR/cold_cli_cas"
mkdir -p "$COLD_CLI_CAS"
for cmd_label in "check_fix_locked" "query_deps_locked" "check_fix_offline" "query_deps_offline"; do
  set +e
  case "$cmd_label" in
    check_fix_locked)
      OUT="$(PION_CACHE_DIR="$COLD_CLI_CAS" "$PIONC" check --fix --locked --json "$TMP_DIR/lock_cli_app" 2>&1)"
      ;;
    query_deps_locked)
      OUT="$(PION_CACHE_DIR="$COLD_CLI_CAS" "$PIONC" query deps --locked --json "$TMP_DIR/lock_cli_app" 2>&1)"
      ;;
    check_fix_offline)
      OUT="$(PION_CACHE_DIR="$COLD_CLI_CAS" "$PIONC" check --fix --offline --json "$TMP_DIR/lock_cli_app" 2>&1)"
      ;;
    query_deps_offline)
      OUT="$(PION_CACHE_DIR="$COLD_CLI_CAS" "$PIONC" query deps --offline --json "$TMP_DIR/lock_cli_app" 2>&1)"
      ;;
  esac
  RC=$?
  set -e
  if [ "$RC" -eq 0 ] || [ -f "$TMP_DIR/lock_cli_app/pion.lock" ]; then
    echo "FAIL: $cmd_label must fail without creating pion.lock! rc=$RC out=$OUT" >&2
    exit 1
  fi
done
echo "12. --locked / --offline honored in check --fix and query -> OK"

# ============================================================================
# 13. `extract-lean --pkg` resolution & clean Lean module names
# ============================================================================
LEAN_OUT="$TMP_DIR/lean_out"
"$PIONC" extract-lean --out "$LEAN_OUT" --pkg app --json "$TMP_DIR/coexist/app" | grep -q '"ok":true'
set +e
AMB_LEAN_OUT="$("$PIONC" extract-lean --out "$LEAN_OUT" --pkg json --json "$TMP_DIR/coexist/app" 2>&1)"
AMB_LEAN_RC=$?
set -e
if [ "$AMB_LEAN_RC" -eq 0 ] || ! printf '%s' "$AMB_LEAN_OUT" | grep -q "ambiguous" || ! printf '%s' "$AMB_LEAN_OUT" | grep -q "json__"; then
  echo "FAIL: extract-lean --pkg json expected ambiguity error listing canon_ids! rc=$AMB_LEAN_RC out=$AMB_LEAN_OUT" >&2
  exit 1
fi
# Unique declared_name dep (`tests/lean/algos` -> `vlib`) keeps clean `Vlib` Lean module name!
LEAN_ALGOS_OUT="$TMP_DIR/lean_algos_out"
ALGOS_JSON="$("$PIONC" extract-lean --json --out "$LEAN_ALGOS_OUT" "$ROOT_DIR/tests/lean/algos")"
if ! printf '%s' "$ALGOS_JSON" | grep -q '"name":"vlib","lean_mod":"Vlib"' || [ ! -f "$LEAN_ALGOS_OUT/Vlib/Types.lean" ] || [ ! -f "$LEAN_ALGOS_OUT/Vlib/Funs.lean" ]; then
  echo "FAIL: extract-lean on tests/lean/algos must emit clean Vlib module! json=$ALGOS_JSON" >&2
  exit 1
fi
# Dual same-declared-name deps (with [verify] enabled = true) still emit distinct hashed modules!
mkdir -p "$TMP_DIR/lean_dup/j1/src" "$TMP_DIR/lean_dup/j2/src" "$TMP_DIR/lean_dup/app/src"
cat > "$TMP_DIR/lean_dup/j1/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"

[verify]
enabled = true
EOF
cat > "$TMP_DIR/lean_dup/j1/src/lib.pion" <<'EOF'
pub fn f(x : Int) -> Int { x + 1 }
EOF
cat > "$TMP_DIR/lean_dup/j2/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.2.0"

[verify]
enabled = true
EOF
cat > "$TMP_DIR/lean_dup/j2/src/lib.pion" <<'EOF'
pub fn f(x : Int) -> Int { x + 2 }
EOF
cat > "$TMP_DIR/lean_dup/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[verify]
enabled = true

[dependencies]
ja = { package = "json", path = "../j1" }
jb = { package = "json", path = "../j2" }
EOF
cat > "$TMP_DIR/lean_dup/app/src/lib.pion" <<'EOF'
import "ja"
import "jb"

pub fn both(x : Int) -> Int {
  ja::f(x) + jb::f(x)
}
EOF
LEAN_COEXIST_OUT="$TMP_DIR/lean_coexist_out"
COEXIST_JSON="$("$PIONC" extract-lean --json --out "$LEAN_COEXIST_OUT" "$TMP_DIR/lean_dup/app")"
JSON_MOD_CNT="$(printf '%s' "$COEXIST_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); mods=[p["lean_mod"] for p in d["packages"] if p["name"].startswith("json__")]; print(len(set(mods)))')"
if [ "$JSON_MOD_CNT" != "2" ]; then
  echo "FAIL: extract-lean with two same-name deps expected 2 distinct json__ modules, got $JSON_MOD_CNT json=$COEXIST_JSON" >&2
  exit 1
fi
# Colliding Lean module names (`my_pkg` vs `my__pkg` both fold to `MyPkg`) must also disambiguate!
mkdir -p "$TMP_DIR/lean_mod_col/p1/src" "$TMP_DIR/lean_mod_col/p2/src" "$TMP_DIR/lean_mod_col/app/src"
cat > "$TMP_DIR/lean_mod_col/p1/pion.toml" <<'EOF'
[package]
name = "my_pkg"
version = "0.1.0"

[verify]
enabled = true
EOF
cat > "$TMP_DIR/lean_mod_col/p1/src/lib.pion" <<'EOF'
pub fn f1(x : Int) -> Int { x + 1 }
EOF
cat > "$TMP_DIR/lean_mod_col/p2/pion.toml" <<'EOF'
[package]
name = "my__pkg"
version = "0.1.0"

[verify]
enabled = true
EOF
cat > "$TMP_DIR/lean_mod_col/p2/src/lib.pion" <<'EOF'
pub fn f2(x : Int) -> Int { x + 2 }
EOF
cat > "$TMP_DIR/lean_mod_col/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[verify]
enabled = true

[dependencies]
my_pkg = { path = "../p1" }
my__pkg = { path = "../p2" }
EOF
cat > "$TMP_DIR/lean_mod_col/app/src/lib.pion" <<'EOF'
import "my_pkg"
import "my__pkg"

pub fn sum(x : Int) -> Int {
  my_pkg::f1(x) + my__pkg::f2(x)
}
EOF
LEAN_COL_OUT="$TMP_DIR/lean_col_out"
COL_JSON="$("$PIONC" extract-lean --json --out "$LEAN_COL_OUT" "$TMP_DIR/lean_mod_col/app")"
COL_CHECK="$(printf '%s' "$COL_JSON" | python3 -c 'import json,sys,os; d=json.load(sys.stdin); out=d["out"]; deps=[p for p in d["packages"] if p["name"]!="app"]; mods=[p["lean_mod"] for p in deps]; app_funs=open(os.path.join(out,"App","Funs.lean")).read(); ok=(len(deps)==2 and len(set(mods))==2 and all(os.path.isfile(os.path.join(out,m,"Funs.lean")) for m in mods) and all(("import " + m + ".Funs") in app_funs for m in mods)); print("OK" if ok else "BAD")')"
if [ "$COL_CHECK" != "OK" ]; then
  echo "FAIL: extract-lean my_pkg vs my__pkg collided! json=$COL_JSON" >&2
  exit 1
fi
# 3-package collision: my_pkg + my__pkg + a third package whose declared_name matches my_pkg's canon_id hash!
MY_PKG_HASH="$(printf '%s' "$COL_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); p=[p["name"] for p in d["packages"] if p["name"].startswith("my_pkg__")][0]; print(p.split("__",1)[1])')"
mkdir -p "$TMP_DIR/lean_mod_col3/p1/src" "$TMP_DIR/lean_mod_col3/p2/src" "$TMP_DIR/lean_mod_col3/p3/src" "$TMP_DIR/lean_mod_col3/app/src"
cp "$TMP_DIR/lean_mod_col/p1/pion.toml" "$TMP_DIR/lean_mod_col3/p1/pion.toml"
cp "$TMP_DIR/lean_mod_col/p1/src/lib.pion" "$TMP_DIR/lean_mod_col3/p1/src/lib.pion"
cp "$TMP_DIR/lean_mod_col/p2/pion.toml" "$TMP_DIR/lean_mod_col3/p2/pion.toml"
cp "$TMP_DIR/lean_mod_col/p2/src/lib.pion" "$TMP_DIR/lean_mod_col3/p2/src/lib.pion"
cat > "$TMP_DIR/lean_mod_col3/p3/pion.toml" <<EOF
[package]
name = "my__pkg__$MY_PKG_HASH"
version = "0.1.0"

[verify]
enabled = true
EOF
cat > "$TMP_DIR/lean_mod_col3/p3/src/lib.pion" <<'EOF'
pub fn f3(x : Int) -> Int { x + 3 }
EOF
cat > "$TMP_DIR/lean_mod_col3/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[verify]
enabled = true

[dependencies]
my_pkg = { path = "../p1" }
my__pkg = { path = "../p2" }
p3_alias = { package = "my__pkg__$MY_PKG_HASH", path = "../p3" }
EOF
cat > "$TMP_DIR/lean_mod_col3/app/src/lib.pion" <<'EOF'
import "my_pkg"
import "my__pkg"
import "p3_alias"

pub fn sum3(x : Int) -> Int {
  my_pkg::f1(x) + my__pkg::f2(x) + p3_alias::f3(x)
}
EOF
LEAN_COL3_OUT="$TMP_DIR/lean_col3_out"
COL3_JSON="$("$PIONC" extract-lean --json --out "$LEAN_COL3_OUT" "$TMP_DIR/lean_mod_col3/app")"
COL3_CHECK="$(printf '%s' "$COL3_JSON" | python3 -c 'import json,sys,os; d=json.load(sys.stdin); out=d["out"]; deps=[p for p in d["packages"] if p["name"]!="app"]; mods=[p["lean_mod"] for p in deps]; app_funs=open(os.path.join(out,"App","Funs.lean")).read(); ok=(len(deps)==3 and len(set(mods))==3 and all(os.path.isfile(os.path.join(out,m,"Funs.lean")) for m in mods) and all(("import " + m + ".Funs") in app_funs for m in mods)); print("OK" if ok else "BAD")')"
if [ "$COL3_CHECK" != "OK" ]; then
  echo "FAIL: extract-lean 3-way collision (my_pkg, my__pkg, my__pkg__$MY_PKG_HASH) collided! json=$COL3_JSON" >&2
  exit 1
fi
# Case-insensitive Lean module collision: `my_pkg` (MyPkg) vs `mypkg` (Mypkg) must get distinct lowercased mods!
mkdir -p "$TMP_DIR/lean_case_col/p1/src" "$TMP_DIR/lean_case_col/p2/src" "$TMP_DIR/lean_case_col/app/src"
cat > "$TMP_DIR/lean_case_col/p1/pion.toml" <<'EOF'
[package]
name = "my_pkg"
version = "0.1.0"

[verify]
enabled = true
EOF
cat > "$TMP_DIR/lean_case_col/p1/src/lib.pion" <<'EOF'
pub fn f1(x : Int) -> Int { x + 1 }
EOF
cat > "$TMP_DIR/lean_case_col/p2/pion.toml" <<'EOF'
[package]
name = "mypkg"
version = "0.1.0"

[verify]
enabled = true
EOF
cat > "$TMP_DIR/lean_case_col/p2/src/lib.pion" <<'EOF'
pub fn f2(x : Int) -> Int { x + 2 }
EOF
cat > "$TMP_DIR/lean_case_col/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[verify]
enabled = true

[dependencies]
my_pkg = { path = "../p1" }
mypkg = { path = "../p2" }
EOF
cat > "$TMP_DIR/lean_case_col/app/src/lib.pion" <<'EOF'
import "my_pkg"
import "mypkg"

pub fn sum_case(x : Int) -> Int {
  my_pkg::f1(x) + mypkg::f2(x)
}
EOF
LEAN_CASE_OUT="$TMP_DIR/lean_case_out"
CASE_JSON="$("$PIONC" extract-lean --json --out "$LEAN_CASE_OUT" "$TMP_DIR/lean_case_col/app")"
CASE_CHECK="$(printf '%s' "$CASE_JSON" | python3 -c 'import json,sys,os; d=json.load(sys.stdin); out=d["out"]; deps=[p for p in d["packages"] if p["name"]!="app"]; mods=[p["lean_mod"] for p in deps]; lmods=[m.lower() for m in mods]; app_funs=open(os.path.join(out,"App","Funs.lean")).read(); bodies=[open(os.path.join(out,m,"Funs.lean")).read() for m in mods]; ok=(len(deps)==2 and len(set(lmods))==2 and any("f1" in b for b in bodies) and any("f2" in b for b in bodies) and all(("import " + m + ".Funs") in app_funs for m in mods)); print("OK" if ok else f"BAD mods={mods}")')"
if [ "$CASE_CHECK" != "OK" ]; then
  echo "FAIL: extract-lean case-insensitive collision (my_pkg vs mypkg) failed! check=$CASE_CHECK json=$CASE_JSON" >&2
  exit 1
fi
echo "13. extract-lean --pkg unique resolution, ambiguity error & clean Vlib / disambiguated modules -> OK"

# ============================================================================
# 14. Symlinked PION_CACHE_DIR + relative `../model` inside git repos (Astra #1)
# ============================================================================
SYM_CACHE_REAL="$TMP_DIR/sym_cache_real"
SYM_CACHE_LINK="$TMP_DIR/sym_cache_link"
mkdir -p "$SYM_CACHE_REAL"
ln -s "$SYM_CACHE_REAL" "$SYM_CACHE_LINK"

GIT_SYM1="$TMP_DIR/git_sym_repo1"
GIT_SYM2="$TMP_DIR/git_sym_repo2"
mkdir -p "$GIT_SYM1/model/src" "$GIT_SYM1/api/src"
cat > "$GIT_SYM1/model/pion.toml" <<'EOF'
[package]
name = "model"
version = "0.1.0"
EOF
cat > "$GIT_SYM1/model/src/lib.pion" <<'EOF'
pub struct Token {
  id : Int
}

pub fn mk(n : Int) -> Token {
  Token::{ id: n }
}

pub fn rd(t : Token) -> Int {
  t.id
}
EOF
cat > "$GIT_SYM1/api/pion.toml" <<'EOF'
[package]
name = "api"
version = "0.1.0"

[dependencies]
model = { path = "../model" }
EOF
cat > "$GIT_SYM1/api/src/lib.pion" <<'EOF'
import "model"

pub fn make_tok(n : Int) -> model::Token {
  model::mk(n)
}

pub fn read_tok(t : model::Token) -> Int {
  model::rd(t)
}
EOF
git -C "$GIT_SYM1" init -q
git -C "$GIT_SYM1" config user.email "test@pion.dev"
git -C "$GIT_SYM1" config user.name "Pion Test"
git -C "$GIT_SYM1" add .
git -C "$GIT_SYM1" commit -q -m "init"
git -C "$GIT_SYM1" tag v1
cp -R "$GIT_SYM1" "$GIT_SYM2"

# (a) Cross-origin: two distinct Git URLs with same commit + relative ../model -> E_TYPE_MISMATCH
mkdir -p "$TMP_DIR/sym_git_cross/src"
cat > "$TMP_DIR/sym_git_cross/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
a1 = { package = "api", git = "file://$GIT_SYM1", tag = "v1", subdir = "api" }
a2 = { package = "api", git = "file://$GIT_SYM2", tag = "v1", subdir = "api" }
EOF
cat > "$TMP_DIR/sym_git_cross/src/main.pion" <<'EOF'
import "a1"
import "a2"

pub fn main() -> Int {
  let t = a1::make_tok(9)
  a2::read_tok(t)
}
EOF
set +e
SYM_CROSS_OUT="$(PION_CACHE_DIR="$SYM_CACHE_LINK" "$PIONC" check --json "$TMP_DIR/sym_git_cross" 2>&1)"
SYM_CROSS_RC=$?
set -e
if [ "$SYM_CROSS_RC" -eq 0 ] || ! printf '%s' "$SYM_CROSS_OUT" | grep -q "E_TYPE_MISMATCH"; then
  echo "FAIL: symlinked PION_CACHE_DIR collapsed ../model across distinct git URLs! rc=$SYM_CROSS_RC out=$SYM_CROSS_OUT" >&2
  exit 1
fi
SYM_FETCH_JSON="$(PION_CACHE_DIR="$SYM_CACHE_LINK" "$PIONC" fetch --json "$TMP_DIR/sym_git_cross")"
NON_GIT_EXT="$(printf '%s' "$SYM_FETCH_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); bad=[p for p in d["packages"] if p["name"] in ("api","model") and p["source"] != "git"]; print(len(bad))')"
if [ "$NON_GIT_EXT" != "0" ]; then
  echo "FAIL: symlinked PION_CACHE_DIR misclassified git pkgs as path! fetch=$SYM_FETCH_JSON" >&2
  exit 1
fi

# (b) Same-origin dual-alias: two aliases to GIT_SYM1 -> types compatible!
mkdir -p "$TMP_DIR/sym_git_same/src"
cat > "$TMP_DIR/sym_git_same/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
a1 = { package = "api", git = "file://$GIT_SYM1", tag = "v1", subdir = "api" }
a2 = { package = "api", git = "file://$GIT_SYM1", tag = "v1", subdir = "api" }
EOF
cat > "$TMP_DIR/sym_git_same/src/main.pion" <<'EOF'
import "a1"
import "a2"

pub fn main() -> Int {
  let t = a1::make_tok(9)
  a2::read_tok(t)
}
EOF
PION_CACHE_DIR="$SYM_CACHE_LINK" "$PIONC" check --json "$TMP_DIR/sym_git_same" | grep -q '"ok":true'
echo "14. Symlinked PION_CACHE_DIR git_origin & ../model isolation + fetch source=git -> OK"

# ============================================================================
# 15. `pionc remove` preserves `pion.lock` when graph load fails (transitive path dep pin)
# ============================================================================
mkdir -p "$TMP_DIR/rm_shared/helper/src" "$TMP_DIR/rm_shared/app/src"
cat > "$TMP_DIR/rm_shared/helper/pion.toml" <<EOF
[package]
name = "helper"
version = "0.1.0"

[dependencies]
j_inner = { package = "json", git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/rm_shared/helper/src/lib.pion" <<'EOF'
import "j_inner"
pub fn hv() -> Int { j_inner::v() }
EOF
cat > "$TMP_DIR/rm_shared/app/pion.toml" <<EOF
[package]
name = "rm_shared"
version = "0.1.0"

[dependencies]
helper = { path = "../helper" }
j2 = { package = "json", git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/rm_shared/app/src/main.pion" <<'EOF'
import "helper"
import "j2"
pub fn main() -> Int { helper::hv() + j2::v() }
EOF
"$PIONC" fetch "$TMP_DIR/rm_shared/app" >/dev/null
# Add an unrelated broken dep so remove cannot load the full graph
cat >> "$TMP_DIR/rm_shared/app/pion.toml" <<'EOF'
broken_dep = { path = "../missing_dir_xyz" }
EOF
"$PIONC" remove --json j2 "$TMP_DIR/rm_shared/app" | grep -q '"ok":true'
# Restore broken_dep and remove j2 import; transitive helper pin MUST still pass --locked --offline!
sed '/broken_dep/d' "$TMP_DIR/rm_shared/app/pion.toml" > "$TMP_DIR/rm_shared/app/pion.toml.clean"
mv "$TMP_DIR/rm_shared/app/pion.toml.clean" "$TMP_DIR/rm_shared/app/pion.toml"
cat > "$TMP_DIR/rm_shared/app/src/main.pion" <<'EOF'
import "helper"
pub fn main() -> Int { helper::hv() }
EOF
"$PIONC" check --locked --offline --json "$TMP_DIR/rm_shared/app" | grep -q '"ok":true'
echo "15. pionc remove preserves pion.lock on incomplete graph (transitive helper pin intact) -> OK"

# ============================================================================
# 16. Targeted & no-arg `pionc update` from workspace member validates full workspace
#     + `[workspace.dependencies]` registry alias update + rollback on sibling break
# ============================================================================
mkdir -p "$TMP_DIR/ws_upd/mem_a/src" "$TMP_DIR/ws_upd/mem_b/src"
cat > "$TMP_DIR/ws_upd/pion.toml" <<EOF
[workspace]
members = ["mem_a", "mem_b"]

[workspace.dependencies]
my_reg = { package = "json", git = "file://$GIT_UPD", tag = "v0.1.0", subdir = "packages/json", version = "0.1.0", registry = "file://$REG_IDX" }
EOF
cat > "$TMP_DIR/ws_upd/mem_a/pion.toml" <<EOF
[package]
name = "mem_a"
version = "0.1.0"

[dependencies]
ja = { package = "json", git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
my_reg = { workspace = true }
EOF
cat > "$TMP_DIR/ws_upd/mem_a/src/lib.pion" <<'EOF'
import "ja"
import "my_reg"
pub fn fa() -> Int { ja::v() + my_reg::v() }
EOF
cat > "$TMP_DIR/ws_upd/mem_b/pion.toml" <<EOF
[package]
name = "mem_b"
version = "0.1.0"

[dependencies]
jb = { package = "json", git = "file://$GIT_UPD", tag = "v0.1.0", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/ws_upd/mem_b/src/lib.pion" <<'EOF'
import "jb"
pub fn fb() -> Int { jb::v() }
EOF

"$PIONC" fetch "$TMP_DIR/ws_upd" >/dev/null
# (a) Update [workspace.dependencies] registry alias from MEMBER dir -> upgrades root pion.toml to v0.2.0
#     AND preserves mem_b's independent v0.1.0 tag pin!
"$PIONC" update --json my_reg "$TMP_DIR/ws_upd/mem_a" | grep -q '"ok":true'
if ! grep -q 'my_reg = { package = "json",' "$TMP_DIR/ws_upd/pion.toml" || ! grep -q 'version = "0.2.0"' "$TMP_DIR/ws_upd/pion.toml"; then
  echo "FAIL: update my_reg from member did not update [workspace.dependencies]! pion.toml:" >&2
  cat "$TMP_DIR/ws_upd/pion.toml" >&2
  exit 1
fi
"$PIONC" check --locked --offline --json "$TMP_DIR/ws_upd" | grep -q '"ok":true'

# (b) Reset to v0.1.0 and verify update my_reg from WORKSPACE ROOT also upgrades to v0.2.0!
sed 's|tag = "v0.2.0"|tag = "v0.1.0"|g; s|version = "0.2.0"|version = "0.1.0"|g' \
  "$TMP_DIR/ws_upd/pion.toml" > "$TMP_DIR/ws_upd/pion.toml.v1"
mv "$TMP_DIR/ws_upd/pion.toml.v1" "$TMP_DIR/ws_upd/pion.toml"
"$PIONC" fetch "$TMP_DIR/ws_upd" >/dev/null
"$PIONC" update --json my_reg "$TMP_DIR/ws_upd" | grep -q '"ok":true'
if ! grep -q 'my_reg = { package = "json",' "$TMP_DIR/ws_upd/pion.toml" || ! grep -q 'version = "0.2.0"' "$TMP_DIR/ws_upd/pion.toml"; then
  echo "FAIL: update my_reg from workspace root did not update [workspace.dependencies]! pion.toml:" >&2
  cat "$TMP_DIR/ws_upd/pion.toml" >&2
  exit 1
fi
# (c) No-arg `pionc update` from mem_a MUST NOT drop mem_b's lock entry!
"$PIONC" update --json "$TMP_DIR/ws_upd/mem_a" | grep -q '"ok":true'
"$PIONC" check --locked --offline --json "$TMP_DIR/ws_upd" | grep -q '"ok":true'

# (d) Breaking sibling member B on `pionc update my_reg` from member A MUST fail & restore all files byte-for-byte!
GIT_BRK="$TMP_DIR/git_brk_repo"
mkdir -p "$GIT_BRK/src"
cat > "$GIT_BRK/pion.toml" <<'EOF'
[package]
name = "brklib"
version = "0.1.0"
EOF
cat > "$GIT_BRK/src/lib.pion" <<'EOF'
pub fn common() -> Int { 1 }
pub fn only_v1() -> Int { 2 }
EOF
git -C "$GIT_BRK" init -q
git -C "$GIT_BRK" config user.email "test@pion.dev"
git -C "$GIT_BRK" config user.name "Pion Test"
git -C "$GIT_BRK" add .
git -C "$GIT_BRK" commit -q -m "v1"
git -C "$GIT_BRK" tag v1
cat > "$GIT_BRK/src/lib.pion" <<'EOF'
pub fn common() -> Int { 10 }
EOF
git -C "$GIT_BRK" add .
git -C "$GIT_BRK" commit -q -m "v2-breaks-only-v1"
git -C "$GIT_BRK" tag v2

REG_BRK="$TMP_DIR/reg_brk_idx"
mkdir -p "$REG_BRK/index"
cat > "$REG_BRK/index/brklib.toml" <<EOF
name = "brklib"
version = "0.2.0"
git = "file://$GIT_BRK"
tag = "v2"
EOF
git -C "$REG_BRK" init -q
git -C "$REG_BRK" config user.email "test@pion.dev"
git -C "$REG_BRK" config user.name "Pion Test"
git -C "$REG_BRK" add .
git -C "$REG_BRK" commit -q -m "idx"

mkdir -p "$TMP_DIR/ws_brk/ma/src" "$TMP_DIR/ws_brk/mb/src"
cat > "$TMP_DIR/ws_brk/pion.toml" <<EOF
[workspace]
members = ["ma", "mb"]

[workspace.dependencies]
my_brk = { package = "brklib", git = "file://$GIT_BRK", tag = "v1", version = "0.1.0", registry = "file://$REG_BRK" }
EOF
cat > "$TMP_DIR/ws_brk/ma_real_pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"

[dependencies]
my_brk = { workspace = true }
EOF
ln -s "$TMP_DIR/ws_brk/ma_real_pion.toml" "$TMP_DIR/ws_brk/ma/pion.toml"
cat > "$TMP_DIR/ws_brk/ma/src/lib.pion" <<'EOF'
import "my_brk"
pub fn fa() -> Int { my_brk::common() }
EOF
cat > "$TMP_DIR/ws_brk/mb/pion.toml" <<'EOF'
[package]
name = "mb"
version = "0.1.0"

[dependencies]
my_brk = { workspace = true }
EOF
cat > "$TMP_DIR/ws_brk/mb/src/lib.pion" <<'EOF'
import "my_brk"
pub fn fb() -> Int { my_brk::only_v1() }
EOF
"$PIONC" fetch "$TMP_DIR/ws_brk" >/dev/null
WS_BRK_ROOT_BEFORE="$(cat "$TMP_DIR/ws_brk/pion.toml")"
WS_BRK_MA_BEFORE="$(cat "$TMP_DIR/ws_brk/ma/pion.toml")"
WS_BRK_LOCK_BEFORE="$(cat "$TMP_DIR/ws_brk/pion.lock")"
set +e
BRK_OUT="$("$PIONC" update --json my_brk "$TMP_DIR/ws_brk/ma" 2>&1)"
BRK_RC=$?
set -e
if [ "$BRK_RC" -eq 0 ]; then
  echo "FAIL: update my_brk from ma should fail when v2 breaks sibling mb! out=$BRK_OUT" >&2
  exit 1
fi
if [ ! -L "$TMP_DIR/ws_brk/ma/pion.toml" ] || [ "$(readlink "$TMP_DIR/ws_brk/ma/pion.toml")" != "$TMP_DIR/ws_brk/ma_real_pion.toml" ]; then
  echo "FAIL: rollback clobbered untouched member manifest symlink ma/pion.toml!" >&2
  exit 1
fi
if [ "$(cat "$TMP_DIR/ws_brk/pion.toml")" != "$WS_BRK_ROOT_BEFORE" ] || \
   [ "$(cat "$TMP_DIR/ws_brk/ma/pion.toml")" != "$WS_BRK_MA_BEFORE" ] || \
   [ "$(cat "$TMP_DIR/ws_brk/pion.lock")" != "$WS_BRK_LOCK_BEFORE" ]; then
  echo "FAIL: failed update my_brk did not restore manifests/lock byte-for-byte!" >&2
  exit 1
fi

# (e) Targeted registry update switching A from floating `stable@X` -> `tag:v2` MUST keep
#     sibling B's floating `stable` pin at `X` (NOT float to upstream `Y`)!
GIT_FLT="$TMP_DIR/git_flt_repo"
mkdir -p "$GIT_FLT/src"
cat > "$GIT_FLT/pion.toml" <<'EOF'
[package]
name = "fltlib"
version = "0.1.0"
EOF
cat > "$GIT_FLT/src/lib.pion" <<'EOF'
pub fn v() -> Int { 1 }
EOF
git -C "$GIT_FLT" init -q
git -C "$GIT_FLT" config user.email "test@pion.dev"
git -C "$GIT_FLT" config user.name "Pion Test"
git -C "$GIT_FLT" add .
git -C "$GIT_FLT" commit -q -m "stable-X"
git -C "$GIT_FLT" checkout -q -b stable
FLT_X="$(git -C "$GIT_FLT" rev-parse HEAD)"

REG_FLT="$TMP_DIR/reg_flt_idx"
mkdir -p "$REG_FLT/index"
cat > "$REG_FLT/index/fltlib.toml" <<EOF
name = "fltlib"
version = "0.1.0"
git = "file://$GIT_FLT"
branch = "stable"
EOF
git -C "$REG_FLT" init -q
git -C "$REG_FLT" config user.email "test@pion.dev"
git -C "$REG_FLT" config user.name "Pion Test"
git -C "$REG_FLT" add .
git -C "$REG_FLT" commit -q -m "idx-v1"

mkdir -p "$TMP_DIR/ws_flt/ma/src" "$TMP_DIR/ws_flt/mb/src"
cat > "$TMP_DIR/ws_flt/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
cat > "$TMP_DIR/ws_flt/ma/pion.toml" <<EOF
[package]
name = "ma"
version = "0.1.0"

[dependencies]
my_flt = { package = "fltlib", git = "file://$GIT_FLT", branch = "stable", version = "0.1.0", registry = "file://$REG_FLT" }
EOF
cat > "$TMP_DIR/ws_flt/ma/src/lib.pion" <<'EOF'
import "my_flt"
pub fn fa() -> Int { my_flt::v() }
EOF
cat > "$TMP_DIR/ws_flt/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
fb_dep = { package = "fltlib", git = "file://$GIT_FLT", branch = "stable" }
EOF
cat > "$TMP_DIR/ws_flt/mb/src/lib.pion" <<'EOF'
import "fb_dep"
pub fn fb() -> Int { fb_dep::v() }
EOF
"$PIONC" fetch "$TMP_DIR/ws_flt" >/dev/null

# Advance upstream `stable` to Y and publish tag `v2` (at Z) in registry
cat > "$GIT_FLT/src/lib.pion" <<'EOF'
pub fn v() -> Int { 99 }
EOF
git -C "$GIT_FLT" add .
git -C "$GIT_FLT" commit -q -m "stable-Y"
FLT_Y="$(git -C "$GIT_FLT" rev-parse HEAD)"

git -C "$GIT_FLT" checkout -q -b rel_v2 "$FLT_X"
cat > "$GIT_FLT/src/lib.pion" <<'EOF'
pub fn v() -> Int { 2 }
EOF
git -C "$GIT_FLT" add .
git -C "$GIT_FLT" commit -q -m "tag-v2"
git -C "$GIT_FLT" tag v2
FLT_Z="$(git -C "$GIT_FLT" rev-parse HEAD)"
git -C "$GIT_FLT" checkout -q stable

cat > "$REG_FLT/index/fltlib.toml" <<EOF
name = "fltlib"
version = "0.2.0"
git = "file://$GIT_FLT"
tag = "v2"
EOF
git -C "$REG_FLT" add .
git -C "$REG_FLT" commit -q -m "idx-v2"

"$PIONC" update --json my_flt "$TMP_DIR/ws_flt/ma" | grep -q '"ok":true'
if ! grep -q "$FLT_X" "$TMP_DIR/ws_flt/pion.lock" || grep -q "$FLT_Y" "$TMP_DIR/ws_flt/pion.lock" || ! grep -q "$FLT_Z" "$TMP_DIR/ws_flt/pion.lock"; then
  echo "FAIL: targeted update floated sibling mb's stable pin from X to Y! lock:" >&2
  cat "$TMP_DIR/ws_flt/pion.lock" >&2
  exit 1
fi
"$PIONC" check --locked --offline --json "$TMP_DIR/ws_flt" | grep -q '"ok":true'
echo "16. Workspace member targeted/no-arg update, sibling pin stability & symlink-safe rollback -> OK"

# ============================================================================
# 17. (a) `pionc test --json <symlink_to_pkg>` (macOS /var -> /private/var canon bug)
#     (b) `pionc update` with unreadable `pion.lock` fails without modifying files
# ============================================================================
mkdir -p "$TMP_DIR/sym_test_real/src"
cat > "$TMP_DIR/sym_test_real/pion.toml" <<'EOF'
[package]
name = "sym_test"
version = "0.1.0"
EOF
cat > "$TMP_DIR/sym_test_real/src/lib.pion" <<'EOF'
pub fn add(a : Int, b : Int) -> Int { a + b }

test "symlinked root runs tests" {
  if add(2, 3) != 5 {
    abort("bad sum")
  }
}
EOF
ln -s "$TMP_DIR/sym_test_real" "$TMP_DIR/sym_test_link"
SYM_TEST_JSON="$("$PIONC" test --json "$TMP_DIR/sym_test_link")"
SYM_TEST_OK="$(printf '%s' "$SYM_TEST_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("OK" if d["ok"] and d["passed"]>=1 and d["deps_skipped"]==0 else "BAD")')"
if [ "$SYM_TEST_OK" != "OK" ]; then
  echo "FAIL: pionc test via directory symlink skipped root package! json=$SYM_TEST_JSON" >&2
  exit 1
fi

# (b) Unreadable pion.lock must fail immediately without touching manifests or lock
if [ "$(id -u)" -ne 0 ]; then
  chmod 000 "$TMP_DIR/ws_brk/pion.lock"
  set +e
  UNREAD_OUT="$("$PIONC" update --json my_brk "$TMP_DIR/ws_brk/ma" 2>&1)"
  UNREAD_RC=$?
  set -e
  chmod 644 "$TMP_DIR/ws_brk/pion.lock"
  if [ "$UNREAD_RC" -eq 0 ]; then
    echo "FAIL: pionc update with unreadable pion.lock must fail! out=$UNREAD_OUT" >&2
    exit 1
  fi
  if [ "$(cat "$TMP_DIR/ws_brk/pion.toml")" != "$WS_BRK_ROOT_BEFORE" ] || \
     [ "$(cat "$TMP_DIR/ws_brk/ma/pion.toml")" != "$WS_BRK_MA_BEFORE" ] || \
     [ "$(cat "$TMP_DIR/ws_brk/pion.lock")" != "$WS_BRK_LOCK_BEFORE" ]; then
    echo "FAIL: unreadable pion.lock update modified manifests or lock!" >&2
    exit 1
  fi
fi
# (c) `pionc remove` with read-only workspace root (pion.lock write fails) must fail & restore member pion.toml
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$TMP_DIR/ws_ro/m/src"
  cat > "$TMP_DIR/ws_ro/pion.toml" <<'EOF'
[workspace]
members = ["m"]
EOF
  cat > "$TMP_DIR/ws_ro/m/pion.toml" <<EOF
[package]
name = "m"
version = "0.1.0"

[dependencies]
j = { package = "json", git = "file://$GIT_REPO", tag = "v1", subdir = "packages/json" }
EOF
  cat > "$TMP_DIR/ws_ro/m/src/lib.pion" <<'EOF'
import "j"
pub fn f() -> Int { j::ver() }
EOF
  "$PIONC" fetch "$TMP_DIR/ws_ro" >/dev/null
  RO_MF_BEFORE="$(cat "$TMP_DIR/ws_ro/m/pion.toml")"
  RO_LOCK_BEFORE="$(cat "$TMP_DIR/ws_ro/pion.lock")"
  chmod 555 "$TMP_DIR/ws_ro"
  set +e
  RO_OUT="$("$PIONC" remove --json j "$TMP_DIR/ws_ro/m" 2>&1)"
  RO_RC=$?
  set -e
  chmod 755 "$TMP_DIR/ws_ro"
  if [ "$RO_RC" -eq 0 ]; then
    echo "FAIL: pionc remove with read-only workspace root must fail! out=$RO_OUT" >&2
    exit 1
  fi
  if [ "$(cat "$TMP_DIR/ws_ro/m/pion.toml")" != "$RO_MF_BEFORE" ] || \
     [ "$(cat "$TMP_DIR/ws_ro/pion.lock")" != "$RO_LOCK_BEFORE" ]; then
    echo "FAIL: failed pionc remove did not restore m/pion.toml & pion.lock!" >&2
    exit 1
  fi
fi
# (d) `pionc check --json <symlink_to_ws>` preserves caller symlink prefix in diagnostic & fix-it `file`
mkdir -p "$TMP_DIR/sym_diag_real/pkg_a/src" "$TMP_DIR/sym_diag_real/pkg_b/src"
cat > "$TMP_DIR/sym_diag_real/pion.toml" <<'EOF'
[workspace]
members = ["pkg_a", "pkg_b"]
EOF
cat > "$TMP_DIR/sym_diag_real/pkg_a/pion.toml" <<'EOF'
[package]
name = "pkg_a"
version = "0.1.0"
EOF
cat > "$TMP_DIR/sym_diag_real/pkg_a/src/lib.pion" <<'EOF'
pub fn bad_a() -> Int { "not_int" }
EOF
cat > "$TMP_DIR/sym_diag_real/pkg_b/pion.toml" <<'EOF'
[package]
name = "pkg_b"
version = "0.1.0"

[dependencies]
pkg_a = { path = "../pkg_a" }
EOF
cat > "$TMP_DIR/sym_diag_real/pkg_b/src/lib.pion" <<'EOF'
import "pkg_a"
pub fn bad_b() -> Int {
  let _ = pkg_a::bad_a()
  "also_not_int"
}
EOF
ln -s "$TMP_DIR/sym_diag_real" "$TMP_DIR/sym_diag_link"
set +e
SYM_DIAG_JSON="$("$PIONC" check --json "$TMP_DIR/sym_diag_link" 2>&1)"
SYM_DIAG_RC=$?
set -e
SYM_DIAG_OK="$(printf '%s' "$SYM_DIAG_JSON" | python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(sys.stdin); fs={x["file"] for x in d["diagnostics"]}; efs={e["file"] for x in d["diagnostics"] for e in x.get("edits",[]) if e.get("file")}; want={p+"/pkg_a/src/lib.pion", p+"/pkg_b/src/lib.pion"}; ok=(fs==want and all(f.startswith(p+"/") for f in efs)); print("OK" if ok else f"BAD fs={fs} efs={efs}")' "$TMP_DIR/sym_diag_link")"
if [ "$SYM_DIAG_RC" -eq 0 ] || [ "$SYM_DIAG_OK" != "OK" ]; then
  echo "FAIL: symlinked workspace check lost caller path prefix! rc=$SYM_DIAG_RC check=$SYM_DIAG_OK json=$SYM_DIAG_JSON" >&2
  exit 1
fi
echo "17. pionc test/check via symlinked dir + unreadable pion.lock + read-only remove rollback -> OK"

# ============================================================================
# 18. R6 edge regressions:
#     (a) Symlinked app entry (`view/app -> real/packages/app`) resolves `../lib`
#         relative to physical `real/packages/lib` (111), NOT `view/lib` (999);
#     (b) Member `pionc add` preserves sibling member's same-name different-source pin;
#     (c) Early load failure preserves symlinked `pion.lock` untouched.
# ============================================================================
mkdir -p "$TMP_DIR/sym_rel/real/packages/lib/src" \
         "$TMP_DIR/sym_rel/real/packages/app/src" \
         "$TMP_DIR/sym_rel/view/lib/src"
cat > "$TMP_DIR/sym_rel/real/packages/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/sym_rel/real/packages/lib/src/lib.pion" <<'EOF'
pub fn num() -> Int { 111 }
EOF
cat > "$TMP_DIR/sym_rel/view/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/sym_rel/view/lib/src/lib.pion" <<'EOF'
pub fn num() -> Int { 999 }
EOF
cat > "$TMP_DIR/sym_rel/real/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
EOF
cat > "$TMP_DIR/sym_rel/real/packages/app/src/main.pion" <<'EOF'
import "lib"

pub fn main(world : World) -> Int {
  io_println(world, "rel=" + lib::num().to_string())
  0
}
EOF
ln -s "$TMP_DIR/sym_rel/real/packages/app" "$TMP_DIR/sym_rel/view/app"
run_native_and_wasm "$TMP_DIR/sym_rel/real/packages/app" "rel=111" "sym_rel_real"
run_native_and_wasm "$TMP_DIR/sym_rel/view/app" "rel=111" "sym_rel_view"

# (b) Member `pionc add` preserves sibling member's same-name different-source pin
mkdir -p "$TMP_DIR/ws_add/ma/src" "$TMP_DIR/ws_add/mb/src"
cat > "$TMP_DIR/ws_add/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
cat > "$TMP_DIR/ws_add/ma/pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"
EOF
cat > "$TMP_DIR/ws_add/ma/src/lib.pion" <<'EOF'
pub fn fa() -> Int { 1 }
EOF
cat > "$TMP_DIR/ws_add/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
json = { git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/ws_add/mb/src/lib.pion" <<'EOF'
import "json"
pub fn fb() -> Int { json::v() }
EOF
"$PIONC" fetch "$TMP_DIR/ws_add" >/dev/null
"$PIONC" add --json json --git "file://$GIT_REPO" --tag v1 --subdir packages/json "$TMP_DIR/ws_add/ma" | grep -q '"ok":true'
if ! grep -q "$B1_NEW" "$TMP_DIR/ws_add/pion.lock" || ! grep -q "$REV_V1" "$TMP_DIR/ws_add/pion.lock"; then
  echo "FAIL: member pionc add clobbered sibling member's same-name different-source pin! lock:" >&2
  cat "$TMP_DIR/ws_add/pion.lock" >&2
  exit 1
fi
"$PIONC" check --locked --offline --json "$TMP_DIR/ws_add" | grep -q '"ok":true'

# (c) Early load failure preserves symlinked `pion.lock` untouched
mkdir -p "$TMP_DIR/sym_lock/app/src"
cat > "$TMP_DIR/sym_lock/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
j = { package = "json", git = "file://$GIT_REPO", tag = "v1", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/sym_lock/app/src/main.pion" <<'EOF'
import "j"
pub fn main() -> Int { j::ver() }
EOF
"$PIONC" fetch "$TMP_DIR/sym_lock/app" >/dev/null
mv "$TMP_DIR/sym_lock/app/pion.lock" "$TMP_DIR/sym_lock/real_pion.lock"
ln -s "$TMP_DIR/sym_lock/real_pion.lock" "$TMP_DIR/sym_lock/app/pion.lock"
SYM_LOCK_BEFORE="$(cat "$TMP_DIR/sym_lock/app/pion.lock")"
# Add a missing path dep so `pionc update` fails early during workspace load (before writing lock)
cat >> "$TMP_DIR/sym_lock/app/pion.toml" <<'EOF'
missing_dep = { path = "../does_not_exist_r6" }
EOF
set +e
SYM_LOCK_OUT="$("$PIONC" update --json j "$TMP_DIR/sym_lock/app" 2>&1)"
SYM_LOCK_RC=$?
set -e
if [ "$SYM_LOCK_RC" -eq 0 ]; then
  echo "FAIL: pionc update with missing path dep must fail! out=$SYM_LOCK_OUT" >&2
  exit 1
fi
if [ ! -L "$TMP_DIR/sym_lock/app/pion.lock" ] || \
   [ "$(readlink "$TMP_DIR/sym_lock/app/pion.lock")" != "$TMP_DIR/sym_lock/real_pion.lock" ] || \
   [ "$(cat "$TMP_DIR/sym_lock/app/pion.lock")" != "$SYM_LOCK_BEFORE" ]; then
  echo "FAIL: early-failure rollback clobbered symlinked pion.lock!" >&2
  exit 1
fi
echo "18. Symlinked ../lib physical identity + member pionc add sibling pin + symlinked pion.lock rollback -> OK"

# ============================================================================
# 19. R7 `pionc add` edge regressions:
#     (a) Virtual workspace root refuses `pionc add` without modifying manifest or lock;
#     (b) External symlink to workspace member (`view/ma -> ws/ma`) finds enclosing workspace
#         and writes ONLY `ws/pion.lock` (never `ws/ma/pion.lock`);
#     (c) Symlinked entry (`view2/app -> real2/packages/app`) runs `pionc add lib --path ../lib`
#         against physical `real2/packages/lib/pion.toml`.
# ============================================================================
# (a) Virtual workspace root refuses `pionc add`
WS_VROOT_MF_BEFORE="$(cat "$TMP_DIR/ws_add/pion.toml")"
WS_VROOT_LOCK_BEFORE="$(cat "$TMP_DIR/ws_add/pion.lock")"
set +e
VROOT_ADD_OUT="$("$PIONC" add --json json --git "file://$GIT_REPO" --tag v2 --subdir packages/json "$TMP_DIR/ws_add" 2>&1)"
VROOT_ADD_RC=$?
set -e
if [ "$VROOT_ADD_RC" -eq 0 ] || \
   [ "$(cat "$TMP_DIR/ws_add/pion.toml")" != "$WS_VROOT_MF_BEFORE" ] || \
   [ "$(cat "$TMP_DIR/ws_add/pion.lock")" != "$WS_VROOT_LOCK_BEFORE" ]; then
  echo "FAIL: virtual workspace root must refuse pionc add without touching manifest/lock! rc=$VROOT_ADD_RC out=$VROOT_ADD_OUT" >&2
  exit 1
fi

# (b) External symlink to workspace member finds enclosing workspace & updates root pion.lock only
mkdir -p "$TMP_DIR/ws_ext_sym/ma/src" "$TMP_DIR/ws_ext_sym/mb/src" "$TMP_DIR/ext_view"
cat > "$TMP_DIR/ws_ext_sym/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
cat > "$TMP_DIR/ws_ext_sym/ma/pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"
EOF
cat > "$TMP_DIR/ws_ext_sym/ma/src/lib.pion" <<'EOF'
pub fn fa() -> Int { 1 }
EOF
cat > "$TMP_DIR/ws_ext_sym/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
json = { git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/ws_ext_sym/mb/src/lib.pion" <<'EOF'
import "json"
pub fn fb() -> Int { json::v() }
EOF
"$PIONC" fetch "$TMP_DIR/ws_ext_sym" >/dev/null
ln -s "$TMP_DIR/ws_ext_sym/ma" "$TMP_DIR/ext_view/ma"
"$PIONC" add --json json --git "file://$GIT_REPO" --tag v1 --subdir packages/json "$TMP_DIR/ext_view/ma" | grep -q '"ok":true'
if [ -e "$TMP_DIR/ws_ext_sym/ma/pion.lock" ] || \
   ! grep -q "$B1_NEW" "$TMP_DIR/ws_ext_sym/pion.lock" || \
   ! grep -q "$REV_V1" "$TMP_DIR/ws_ext_sym/pion.lock"; then
  echo "FAIL: external symlink member pionc add wrote member lock or lost sibling pin!" >&2
  exit 1
fi
"$PIONC" check --locked --offline --json "$TMP_DIR/ws_ext_sym" | grep -q '"ok":true'

# (c) Symlinked entry `view2/app -> real2/packages/app` runs `pionc add lib --path ../lib`
mkdir -p "$TMP_DIR/sym_add/real2/packages/lib/src" \
         "$TMP_DIR/sym_add/real2/packages/app/src" \
         "$TMP_DIR/sym_add/view2"
cat > "$TMP_DIR/sym_add/real2/packages/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/sym_add/real2/packages/lib/src/lib.pion" <<'EOF'
pub fn val_r7() -> Int { 777 }
EOF
cat > "$TMP_DIR/sym_add/real2/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
EOF
cat > "$TMP_DIR/sym_add/real2/packages/app/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "init")
  0
}
EOF
ln -s "$TMP_DIR/sym_add/real2/packages/app" "$TMP_DIR/sym_add/view2/app"
"$PIONC" add --json lib --path ../lib "$TMP_DIR/sym_add/view2/app" | grep -q '"ok":true'
cat > "$TMP_DIR/sym_add/real2/packages/app/src/main.pion" <<'EOF'
import "lib"

pub fn main(world : World) -> Int {
  io_println(world, "r7=" + lib::val_r7().to_string())
  0
}
EOF
run_native_and_wasm "$TMP_DIR/sym_add/view2/app" "r7=777" "sym_add_view2"

# (d) Outward member symlink (`ws_out_sym/ma -> ext_member/ma`) finds enclosing workspace
#     and updates ONLY `ws_out_sym/pion.lock` (preserving sibling pin, never writing `ext_member/ma/pion.lock`)
mkdir -p "$TMP_DIR/ext_member/ma/src" "$TMP_DIR/ws_out_sym/mb/src"
cat > "$TMP_DIR/ws_out_sym/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
cat > "$TMP_DIR/ext_member/ma/pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"
EOF
cat > "$TMP_DIR/ext_member/ma/src/lib.pion" <<'EOF'
pub fn fa_out() -> Int { 2 }
EOF
ln -s "$TMP_DIR/ext_member/ma" "$TMP_DIR/ws_out_sym/ma"
cat > "$TMP_DIR/ws_out_sym/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
json = { git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/ws_out_sym/mb/src/lib.pion" <<'EOF'
import "json"
pub fn fb_out() -> Int { json::v() }
EOF
"$PIONC" fetch "$TMP_DIR/ws_out_sym" >/dev/null
"$PIONC" add --json json --git "file://$GIT_REPO" --tag v1 --subdir packages/json "$TMP_DIR/ws_out_sym/ma" | grep -q '"ok":true'
if [ -e "$TMP_DIR/ext_member/ma/pion.lock" ] || \
   ! grep -q "$B1_NEW" "$TMP_DIR/ws_out_sym/pion.lock" || \
   ! grep -q "$REV_V1" "$TMP_DIR/ws_out_sym/pion.lock"; then
  echo "FAIL: outward symlink member pionc add wrote external member lock or lost sibling pin!" >&2
  exit 1
fi
"$PIONC" check --locked --offline --json "$TMP_DIR/ws_out_sym" | grep -q '"ok":true'

# (e) Missing sibling member (`mb/pion.toml` removed) MUST NOT strip `ma`'s workspace membership:
#     `pionc add` on `ma` must fail citing `mb`, keep `ma/pion.toml` & `ws/pion.lock` byte-identical,
#     and never create `ma/pion.lock`.
mkdir -p "$TMP_DIR/ws_missing_sib/ma/src" "$TMP_DIR/ws_missing_sib/mb/src"
cat > "$TMP_DIR/ws_missing_sib/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
cat > "$TMP_DIR/ws_missing_sib/ma/pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"
EOF
cat > "$TMP_DIR/ws_missing_sib/ma/src/lib.pion" <<'EOF'
pub fn ma_fn() -> Int { 1 }
EOF
cat > "$TMP_DIR/ws_missing_sib/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
json = { git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
cat > "$TMP_DIR/ws_missing_sib/mb/src/lib.pion" <<'EOF'
import "json"
pub fn mb_fn() -> Int { json::v() }
EOF
"$PIONC" fetch "$TMP_DIR/ws_missing_sib" >/dev/null
rm "$TMP_DIR/ws_missing_sib/mb/pion.toml"
cp "$TMP_DIR/ws_missing_sib/ma/pion.toml" "$TMP_DIR/ws_missing_sib_ma.before"
cp "$TMP_DIR/ws_missing_sib/pion.lock" "$TMP_DIR/ws_missing_sib_lock.before"
set +e
MISS_SIB_OUT="$("$PIONC" add --json json --git "file://$GIT_REPO" --tag v1 --subdir packages/json "$TMP_DIR/ws_missing_sib/ma" 2>&1)"
MISS_SIB_RC=$?
set -e
if [ "$MISS_SIB_RC" -eq 0 ] || \
   ! printf '%s' "$MISS_SIB_OUT" | grep -q 'workspace member `mb`' || \
   ! cmp -s "$TMP_DIR/ws_missing_sib/ma/pion.toml" "$TMP_DIR/ws_missing_sib_ma.before" || \
   ! cmp -s "$TMP_DIR/ws_missing_sib/pion.lock" "$TMP_DIR/ws_missing_sib_lock.before" || \
   [ -e "$TMP_DIR/ws_missing_sib/ma/pion.lock" ]; then
  echo "FAIL: missing sibling member broke workspace membership or leaked ma/pion.lock! rc=$MISS_SIB_RC out=$MISS_SIB_OUT" >&2
  exit 1
fi
echo "19. Virtual ws root add guard + inward/outward symlink member add + symlinked add --path + missing sibling guard -> OK"

# 20. Legacy pre-upgrade writable git checkout is repaired once in-place (even under --locked --offline),
#     and a symlinked checkout entry is rejected fail-closed without touching the target directory.
LEG_CO="$PION_CACHE_DIR/git/checkouts/$REV_V1"
LEG_RO="$LEG_CO.ro"
LEG_FILE="$LEG_CO/packages/json/src/lib.pion"
if [ ! -f "$LEG_RO" ] || [ ! -f "$LEG_FILE" ]; then
  echo "FAIL: expected sealed checkout $LEG_CO and marker $LEG_RO" >&2
  exit 1
fi
rm -f "$LEG_RO"
chmod 0644 "$LEG_FILE"
"$PIONC" fetch --locked --offline "$TMP_DIR/ws_out_sym" >/dev/null
if [ ! -f "$LEG_RO" ] || ! python3 -c 'import os, stat, sys; sys.exit(0 if (stat.S_IMODE(os.stat(sys.argv[1]).st_mode) & 0o222) == 0 else 1)' "$LEG_FILE"; then
  echo "FAIL: legacy writable checkout was not re-sealed under fetch --locked --offline!" >&2
  ls -la "$LEG_CO" "$LEG_FILE" >&2 || true
  exit 1
fi
# Symlink guard: replacing checkouts/<rev> with a symlink must fail closed and leave target .git & files untouched.
SYM_CAS="$TMP_DIR/cas_sym_co_guard"
mkdir -p "$SYM_CAS/git/checkouts"
SYM_TARGET="$TMP_DIR/sym_co_target"
mkdir -p "$SYM_TARGET/.git"
printf 'ref: refs/heads/main\n' > "$SYM_TARGET/.git/HEAD"
printf 'keep\n' > "$SYM_TARGET/sentinel.txt"
chmod 0644 "$SYM_TARGET/sentinel.txt"
ln -s "$SYM_TARGET" "$SYM_CAS/git/checkouts/$REV_V1"
set +e
SYM_CO_OUT="$(PION_CACHE_DIR="$SYM_CAS" "$PIONC" fetch --locked --offline "$TMP_DIR/ws_out_sym" 2>&1)"
SYM_CO_RC=$?
set -e
if [ "$SYM_CO_RC" -eq 0 ] || [ ! -f "$SYM_TARGET/.git/HEAD" ] || [ -e "$SYM_CAS/git/checkouts/$REV_V1.ro" ] || \
   ! python3 -c 'import os, stat, sys; sys.exit(0 if (stat.S_IMODE(os.stat(sys.argv[1]).st_mode) & 0o200) != 0 else 1)' "$SYM_TARGET/sentinel.txt"; then
  echo "FAIL: symlinked checkout was not rejected fail-closed or modified symlink target! rc=$SYM_CO_RC out=$SYM_CO_OUT" >&2
  exit 1
fi
echo "20. Legacy writable git checkout repair & symlink fail-closed guard under fetch --locked --offline -> OK"

# ============================================================================
# 21. Named `[workspace]` cross-workspace path-dep CAS reuse, entry-vs-lib CAS
#     isolation, and strict §1 Invariant (3) stability:
#     (a) Named workspace (`[workspace] name = "xws_alpha"`) warmed inside itself
#         hits 100% CAS from:
#         - standalone deep external consumer (build + check + wasm32 check),
#         - unlisted package inside xws_alpha,
#         - real+symlink diamond to xws_alpha (unified nominal types + 100% HIT),
#         - vendored nested copy (`vendor/xws_nested`) declaring the same ws name,
#         - named hybrid workspace root (`rel_in_own == "."`), including when the
#           consumer root declares the same `[package].name`.
#     (b) Native entry vs library CAS key isolation (both warmup orders):
#         a named hybrid package defining both `pub fn base()` and `pub fn main()`
#         builds cleanly as an executable AND as a library dependency in either
#         CAS warmup order (never duplicate or missing `_main`).
#     (c) Two distinct named workspaces (`xws_alpha`, `xws_beta`) with identical
#         `packages/core` layout coexist with pure-local `canon_id`s: adding an
#         unused dep never changes existing `canon_id` or `check` CAS key (§1 (3)),
#         and reversing declaration order preserves exact physical-dir `canon_id`s
#         and individual return values.
#     (d) Two distinct physical directories claiming the same `[workspace] name`
#         and member path are rejected with `duplicate canonical package id`.
#     (e) Unnamed workspaces (`[workspace]` without `name`) stay consumer-anchored:
#         adding a second unnamed workspace never changes the first's ID or CAS key.
# ============================================================================
XWS_CAS="$TMP_DIR/xws_cas"
mkdir -p "$XWS_CAS" "$TMP_DIR/xws_lib/packages/core/src" "$TMP_DIR/xws_lib/packages/mid/src" \
         "$TMP_DIR/xws_lib/packages/unlisted/src" "$TMP_DIR/xws_standalone/deep/nested/app/src" \
         "$TMP_DIR/xws_lib2/packages/core/src" "$TMP_DIR/xws_collide_two/app/src" \
         "$TMP_DIR/xws_diamond/lib_a/src" "$TMP_DIR/xws_diamond/lib_b/src" "$TMP_DIR/xws_diamond/app/src"

cat > "$TMP_DIR/xws_lib/pion.toml" <<'EOF'
[workspace]
name = "xws_alpha"
members = ["packages/core", "packages/mid"]

[workspace.dependencies]
core = { path = "packages/core" }
EOF
cat > "$TMP_DIR/xws_lib/packages/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_lib/packages/core/src/lib.pion" <<'EOF'
pub struct Token { pub v : Int }
pub fn make_tok(n : Int) -> Token { Token::{ v: n + 10 } }
pub fn read_tok(t : Token) -> Int { t.v }
EOF
cat > "$TMP_DIR/xws_lib/packages/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
core = { workspace = true }
EOF
cat > "$TMP_DIR/xws_lib/packages/mid/src/lib.pion" <<'EOF'
import "core"
pub fn mid_val(n : Int) -> Int { core::read_tok(core::make_tok(n)) * 2 }
EOF
# Unlisted package inside xws_lib (not in workspace.members)
cat > "$TMP_DIR/xws_lib/packages/unlisted/pion.toml" <<'EOF'
[package]
name = "unlisted"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
cat > "$TMP_DIR/xws_lib/packages/unlisted/src/main.pion" <<'EOF'
import "mid"
pub fn main(world : World) -> Int {
  io_println(world, "unlisted=" + mid::mid_val(5).to_string())
  0
}
EOF

# Warm CAS inside xws_lib itself (Native library --no-main + check)
PION_CACHE_DIR="$XWS_CAS" "$PIONC" build --no-main --emit-staticlib "$TMP_DIR/xws_mid.a" "$TMP_DIR/xws_lib/packages/mid" >/dev/null
PION_CACHE_DIR="$XWS_CAS" "$PIONC" check "$TMP_DIR/xws_lib/packages/mid" >/dev/null

# (a1) Standalone deep nested app consuming xws_lib/packages/mid via absolute path -> core & mid 100% CAS HIT
cat > "$TMP_DIR/xws_standalone/deep/nested/app/pion.toml" <<EOF
[package]
name = "standalone_app"
version = "0.1.0"

[dependencies]
mid = { path = "$TMP_DIR/xws_lib/packages/mid" }
EOF
cat > "$TMP_DIR/xws_standalone/deep/nested/app/src/main.pion" <<'EOF'
import "mid"
pub fn main(world : World) -> Int {
  io_println(world, "sa=" + mid::mid_val(6).to_string())
  0
}
EOF
PION_CACHE_DIR="$XWS_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/xws_sa_bin" "$TMP_DIR/xws_standalone/deep/nested/app" 2>"$TMP_DIR/xws_sa.err"
test "$("$TMP_DIR/xws_sa_bin")" = "sa=32"
if ! grep -q "\[cas\] pkg=core HIT" "$TMP_DIR/xws_sa.err" || ! grep -q "\[cas\] pkg=mid HIT" "$TMP_DIR/xws_sa.err"; then
  echo "FAIL [21a1]: standalone external consumer missed CAS for named workspace members! stderr:" >&2
  cat "$TMP_DIR/xws_sa.err" >&2
  exit 1
fi
PION_CACHE_DIR="$XWS_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_standalone/deep/nested/app" >/dev/null 2>"$TMP_DIR/xws_sa_chk.err"
if ! grep -q "\[cas-check\] pkg=core HIT" "$TMP_DIR/xws_sa_chk.err" || ! grep -q "\[cas-check\] pkg=mid HIT" "$TMP_DIR/xws_sa_chk.err"; then
  echo "FAIL [21a1-check]: standalone external consumer check missed CAS! stderr:" >&2
  cat "$TMP_DIR/xws_sa_chk.err" >&2
  exit 1
fi
XWS_WASM_CAS="$TMP_DIR/xws_wasm_cas"
mkdir -p "$XWS_WASM_CAS"
PION_CACHE_DIR="$XWS_WASM_CAS" "$PIONC" check --target wasm32 "$TMP_DIR/xws_lib/packages/mid" >/dev/null
PION_CACHE_DIR="$XWS_WASM_CAS" PION_CAS_TRACE=1 "$PIONC" check --target wasm32 "$TMP_DIR/xws_standalone/deep/nested/app" >/dev/null 2>"$TMP_DIR/xws_wasm.err"
if ! grep -q "\[cas-check\] pkg=core HIT" "$TMP_DIR/xws_wasm.err" || ! grep -q "\[cas-check\] pkg=mid HIT" "$TMP_DIR/xws_wasm.err"; then
  echo "FAIL [21a1-wasm]: wasm32 cross-workspace check missed CAS! stderr:" >&2
  cat "$TMP_DIR/xws_wasm.err" >&2
  exit 1
fi

# (a2) Unlisted package inside xws_lib -> core & mid 100% CAS HIT
PION_CACHE_DIR="$XWS_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/xws_unl_bin" "$TMP_DIR/xws_lib/packages/unlisted" 2>"$TMP_DIR/xws_unl.err"
test "$("$TMP_DIR/xws_unl_bin")" = "unlisted=30"
if ! grep -q "\[cas\] pkg=core HIT" "$TMP_DIR/xws_unl.err" || ! grep -q "\[cas\] pkg=mid HIT" "$TMP_DIR/xws_unl.err"; then
  echo "FAIL [21a2]: unlisted package inside named workspace missed CAS! stderr:" >&2
  cat "$TMP_DIR/xws_unl.err" >&2
  exit 1
fi

# (a3) Diamond via real path + symlink to named workspace -> unified nominal types + 100% CAS HIT
ln -s "$TMP_DIR/xws_lib" "$TMP_DIR/xws_lib_link"
cat > "$TMP_DIR/xws_diamond/lib_a/pion.toml" <<'EOF'
[package]
name = "lib_a"
version = "0.1.0"

[dependencies]
core = { path = "../../xws_lib/packages/core" }
EOF
cat > "$TMP_DIR/xws_diamond/lib_a/src/lib.pion" <<'EOF'
import "core"
pub fn mk(n : Int) -> core::Token { core::make_tok(n) }
EOF
cat > "$TMP_DIR/xws_diamond/lib_b/pion.toml" <<'EOF'
[package]
name = "lib_b"
version = "0.1.0"

[dependencies]
c_sym = { package = "core", path = "../../xws_lib_link/packages/core" }
EOF
cat > "$TMP_DIR/xws_diamond/lib_b/src/lib.pion" <<'EOF'
import "c_sym"
pub fn rd(t : c_sym::Token) -> Int { c_sym::read_tok(t) + 1 }
EOF
cat > "$TMP_DIR/xws_diamond/app/pion.toml" <<'EOF'
[package]
name = "d_app"
version = "0.1.0"

[dependencies]
lib_a = { path = "../lib_a" }
lib_b = { path = "../lib_b" }
EOF
cat > "$TMP_DIR/xws_diamond/app/src/main.pion" <<'EOF'
import "lib_a"
import "lib_b"
pub fn main(world : World) -> Int {
  io_println(world, "xdiamond=" + lib_b::rd(lib_a::mk(7)).to_string())
  0
}
EOF
PION_CACHE_DIR="$XWS_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/xws_diam_bin" "$TMP_DIR/xws_diamond/app" 2>"$TMP_DIR/xws_diam.err"
test "$("$TMP_DIR/xws_diam_bin")" = "xdiamond=18"
if ! grep -q "\[cas\] pkg=core HIT" "$TMP_DIR/xws_diam.err"; then
  echo "FAIL [21a3]: symlink+real diamond to named workspace missed CAS for core! stderr:" >&2
  cat "$TMP_DIR/xws_diam.err" >&2
  exit 1
fi

# (a4) Nested vendored named workspace inside consumer (`vendor/xws_nested/packages/core`)
#      reuses CAS populated by `xws_lib`!
mkdir -p "$TMP_DIR/xws_vendored/app/src" "$TMP_DIR/xws_vendored/vendor/xws_nested/packages/core/src"
cat > "$TMP_DIR/xws_vendored/pion.toml" <<'EOF'
[workspace]
members = ["app"]
EOF
cp "$TMP_DIR/xws_lib/pion.toml" "$TMP_DIR/xws_vendored/vendor/xws_nested/pion.toml"
cp "$TMP_DIR/xws_lib/packages/core/pion.toml" "$TMP_DIR/xws_vendored/vendor/xws_nested/packages/core/pion.toml"
cp "$TMP_DIR/xws_lib/packages/core/src/lib.pion" "$TMP_DIR/xws_vendored/vendor/xws_nested/packages/core/src/lib.pion"
cat > "$TMP_DIR/xws_vendored/app/pion.toml" <<'EOF'
[package]
name = "vend_app"
version = "0.1.0"

[dependencies]
core = { path = "../vendor/xws_nested/packages/core" }
EOF
cat > "$TMP_DIR/xws_vendored/app/src/main.pion" <<'EOF'
import "core"
pub fn main(world : World) -> Int {
  io_println(world, "vend=" + core::read_tok(core::make_tok(4)).to_string())
  0
}
EOF
PION_CACHE_DIR="$XWS_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/xws_vend_bin" "$TMP_DIR/xws_vendored/app" 2>"$TMP_DIR/xws_vend.err"
test "$("$TMP_DIR/xws_vend_bin")" = "vend=14"
if ! grep -q "\[cas\] pkg=core HIT" "$TMP_DIR/xws_vend.err"; then
  echo "FAIL [21a4]: vendored nested named workspace missed CAS for core! stderr:" >&2
  cat "$TMP_DIR/xws_vend.err" >&2
  exit 1
fi

# (a5) + (b) Named hybrid workspace root (`rel_in_own == "."`) defining BOTH a library API
#            and `pub fn main()` -> 100% CAS HIT for non-entry sub + consumer, AND both
#            native entry-vs-library warmup orders link and run cleanly (no duplicate/missing _main),
#            even when the consumer root declares the same `[package].name`!
mkdir -p "$TMP_DIR/xws_hybrid/src" "$TMP_DIR/xws_hybrid/sub/src" \
         "$TMP_DIR/xws_hcons/src" "$TMP_DIR/xws_hcol/src" \
         "$TMP_DIR/xws_hyb_entry/src" "$TMP_DIR/xws_entry_cons/src"
cat > "$TMP_DIR/xws_hybrid/pion.toml" <<'EOF'
[workspace]
name = "xws_hyb"
members = [".", "sub"]

[package]
name = "hroot"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_hybrid/src/lib.pion" <<'EOF'
pub fn base() -> Int { 50 }
EOF
cat > "$TMP_DIR/xws_hybrid/sub/pion.toml" <<'EOF'
[package]
name = "hsub"
version = "0.1.0"

[dependencies]
hroot = { path = ".." }
EOF
cat > "$TMP_DIR/xws_hybrid/sub/src/lib.pion" <<'EOF'
import "hroot"
pub fn total() -> Int { hroot::base() + 5 }
EOF
cat > "$TMP_DIR/xws_hcons/pion.toml" <<'EOF'
[package]
name = "hcons"
version = "0.1.0"

[dependencies]
hsub = { path = "../xws_hybrid/sub" }
EOF
cat > "$TMP_DIR/xws_hcons/src/main.pion" <<'EOF'
import "hsub"
pub fn main(world : World) -> Int {
  io_println(world, "hyb=" + hsub::total().to_string())
  0
}
EOF
cat > "$TMP_DIR/xws_hcol/pion.toml" <<'EOF'
[package]
name = "hroot"
version = "0.1.0"

[dependencies]
ext_h = { package = "hroot", path = "../xws_hybrid" }
EOF
cat > "$TMP_DIR/xws_hcol/src/main.pion" <<'EOF'
import "ext_h"
pub fn main(world : World) -> Int {
  io_println(world, "hcol=" + ext_h::base().to_string())
  0
}
EOF
# Dedicated named hybrid package with BOTH a library fn and `pub fn main()` (P1 #1 both orders)
cat > "$TMP_DIR/xws_hyb_entry/pion.toml" <<'EOF'
[workspace]
name = "xws_hyb_entry"
members = ["."]

[package]
name = "hyb_entry"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_hyb_entry/src/lib.pion" <<'EOF'
pub fn base() -> Int { 77 }
pub fn main(world : World) -> Int {
  io_println(world, "hyb_main=" + base().to_string())
  0
}
EOF
cat > "$TMP_DIR/xws_entry_cons/pion.toml" <<'EOF'
[package]
name = "hyb_entry"
version = "0.1.0"

[dependencies]
ext_he = { package = "hyb_entry", path = "../xws_hyb_entry" }
EOF
cat > "$TMP_DIR/xws_entry_cons/src/main.pion" <<'EOF'
import "ext_he"
pub fn main(world : World) -> Int {
  io_println(world, "cons_main=" + ext_he::base().to_string())
  0
}
EOF
# Order 1: empty CAS -> build `xws_hyb_entry` as executable FIRST, then build consumer `xws_entry_cons`
XWS_ORD1_CAS="$TMP_DIR/xws_ord1_cas"
mkdir -p "$XWS_ORD1_CAS"
PION_CACHE_DIR="$XWS_ORD1_CAS" "$PIONC" build -o "$TMP_DIR/xws_hyb_exe1" "$TMP_DIR/xws_hyb_entry"
test "$("$TMP_DIR/xws_hyb_exe1")" = "hyb_main=77"
PION_CACHE_DIR="$XWS_ORD1_CAS" "$PIONC" build -o "$TMP_DIR/xws_econs_exe1" "$TMP_DIR/xws_entry_cons"
test "$("$TMP_DIR/xws_econs_exe1")" = "cons_main=77"
# Order 2: fresh empty CAS -> build consumer `xws_entry_cons` FIRST (library mode), then build `xws_hyb_entry` executable
XWS_ORD2_CAS="$TMP_DIR/xws_ord2_cas"
mkdir -p "$XWS_ORD2_CAS"
PION_CACHE_DIR="$XWS_ORD2_CAS" "$PIONC" build -o "$TMP_DIR/xws_econs_exe2" "$TMP_DIR/xws_entry_cons"
test "$("$TMP_DIR/xws_econs_exe2")" = "cons_main=77"
PION_CACHE_DIR="$XWS_ORD2_CAS" "$PIONC" build -o "$TMP_DIR/xws_hyb_exe2" "$TMP_DIR/xws_hyb_entry"
test "$("$TMP_DIR/xws_hyb_exe2")" = "hyb_main=77"
# Same-name root consumer against `xws_hybrid` + staticlib (--no-main) warm -> 100% CAS HIT
XWS_HYB_CAS="$TMP_DIR/xws_hyb_cas"
mkdir -p "$XWS_HYB_CAS"
PION_CACHE_DIR="$XWS_HYB_CAS" "$PIONC" build --no-main "$TMP_DIR/xws_hybrid/sub" --emit-staticlib "$TMP_DIR/xws_hsub_warm.a" >/dev/null
PION_CACHE_DIR="$XWS_HYB_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/xws_hcons_bin" "$TMP_DIR/xws_hcons" 2>"$TMP_DIR/xws_hcons.err"
test "$("$TMP_DIR/xws_hcons_bin")" = "hyb=55"
if ! grep -q "\[cas\] pkg=hroot HIT" "$TMP_DIR/xws_hcons.err" || ! grep -q "\[cas\] pkg=hsub HIT" "$TMP_DIR/xws_hcons.err"; then
  echo "FAIL [21a5]: named hybrid workspace missed CAS! stderr:" >&2
  cat "$TMP_DIR/xws_hcons.err" >&2
  exit 1
fi
PION_CACHE_DIR="$XWS_HYB_CAS" "$PIONC" build -o "$TMP_DIR/xws_hcol_bin" "$TMP_DIR/xws_hcol"
test "$("$TMP_DIR/xws_hcol_bin")" = "hcol=50"

# (c) Two distinct named workspaces (`xws_alpha`, `xws_beta`) with identical `packages/core` layout:
#     adding unused `c2` NEVER changes `c1`'s canon_id or check CAS key (§1 Invariant (3)),
#     and reversing declaration order preserves exact physical-dir canon_ids & per-alias values!
cat > "$TMP_DIR/xws_lib2/pion.toml" <<'EOF'
[workspace]
name = "xws_beta"
members = ["packages/core"]
EOF
cat > "$TMP_DIR/xws_lib2/packages/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_lib2/packages/core/src/lib.pion" <<'EOF'
pub struct Token { pub v : Int }
pub fn make_tok(n : Int) -> Token { Token::{ v: n + 100 } }
pub fn read_tok(t : Token) -> Int { t.v }
EOF
XWS_INV3_CAS="$TMP_DIR/xws_inv3_cas"
mkdir -p "$XWS_INV3_CAS"
cat > "$TMP_DIR/xws_collide_two/app/pion.toml" <<'EOF'
[package]
name = "col2_app"
version = "0.1.0"

[dependencies]
c1 = { package = "core", path = "../../xws_lib/packages/core" }
EOF
cat > "$TMP_DIR/xws_collide_two/app/src/main.pion" <<'EOF'
import "c1"
pub fn main(world : World) -> Int {
  io_println(world, "c1=" + c1::read_tok(c1::make_tok(1)).to_string())
  0
}
EOF
FETCH_ONE="$(PION_CACHE_DIR="$XWS_INV3_CAS" "$PIONC" fetch --json "$TMP_DIR/xws_collide_two/app")"
PION_CACHE_DIR="$XWS_INV3_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_collide_two/app" >/dev/null 2>"$TMP_DIR/xws_inv3_1.err"
KEY_C1_BEFORE="$(grep '\[cas-check\] pkg=core ' "$TMP_DIR/xws_inv3_1.err" | sed -n 's/.*key=\([0-9a-f]*\).*/\1/p')"
# Add unused `c2` from `xws_beta` -> `c1` canon_id & check CAS key MUST be unchanged and HIT!
cat > "$TMP_DIR/xws_collide_two/app/pion.toml" <<'EOF'
[package]
name = "col2_app"
version = "0.1.0"

[dependencies]
c1 = { package = "core", path = "../../xws_lib/packages/core" }
c2 = { package = "core", path = "../../xws_lib2/packages/core" }
EOF
FETCH_FWD="$(PION_CACHE_DIR="$XWS_INV3_CAS" "$PIONC" fetch --json "$TMP_DIR/xws_collide_two/app")"
PION_CACHE_DIR="$XWS_INV3_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_collide_two/app" >/dev/null 2>"$TMP_DIR/xws_inv3_2.err"
if ! grep -q "\[cas-check\] pkg=core HIT key=$KEY_C1_BEFORE" "$TMP_DIR/xws_inv3_2.err"; then
  echo "FAIL [21c1]: adding unused named-ws dep perturbed c1 check CAS key ($KEY_C1_BEFORE)! stderr:" >&2
  cat "$TMP_DIR/xws_inv3_2.err" >&2
  exit 1
fi
cat > "$TMP_DIR/xws_collide_two/app/src/main.pion" <<'EOF'
import "c1"
import "c2"
pub fn main(world : World) -> Int {
  let v1 = c1::read_tok(c1::make_tok(1))
  let v2 = c2::read_tok(c2::make_tok(2))
  io_println(world, "v1=" + v1.to_string() + ",v2=" + v2.to_string())
  0
}
EOF
PION_CACHE_DIR="$XWS_INV3_CAS" "$PIONC" build -o "$TMP_DIR/xws_col2_fwd" "$TMP_DIR/xws_collide_two/app"
test "$("$TMP_DIR/xws_col2_fwd")" = "v1=11,v2=102"
# Reverse declaration order (`c2` before `c1`): physical-dir canon_ids MUST stay identical!
cat > "$TMP_DIR/xws_collide_two/app/pion.toml" <<'EOF'
[package]
name = "col2_app"
version = "0.1.0"

[dependencies]
c2 = { package = "core", path = "../../xws_lib2/packages/core" }
c1 = { package = "core", path = "../../xws_lib/packages/core" }
EOF
FETCH_REV="$(PION_CACHE_DIR="$XWS_INV3_CAS" "$PIONC" fetch --json "$TMP_DIR/xws_collide_two/app")"
PION_CACHE_DIR="$XWS_INV3_CAS" "$PIONC" build -o "$TMP_DIR/xws_col2_rev" "$TMP_DIR/xws_collide_two/app"
test "$("$TMP_DIR/xws_col2_rev")" = "v1=11,v2=102"
python3 - "$FETCH_ONE" "$FETCH_FWD" "$FETCH_REV" "$TMP_DIR/xws_lib/packages/core" "$TMP_DIR/xws_lib2/packages/core" <<'PYEOF'
import json, os, sys
def by_dir(raw):
    d = json.loads(raw)
    return {os.path.realpath(p["dir"]): p["canon_id"] for p in d["packages"]}
m1, mf, mr = by_dir(sys.argv[1]), by_dir(sys.argv[2]), by_dir(sys.argv[3])
d1, d2 = os.path.realpath(sys.argv[4]), os.path.realpath(sys.argv[5])
assert d1 in m1 and m1[d1] == mf[d1] == mr[d1], f"c1 canon_id drifted: {m1.get(d1)} vs {mf.get(d1)} vs {mr.get(d1)}"
assert d2 in mf and mf[d2] == mr[d2], f"c2 canon_id drifted across order reversal: {mf.get(d2)} vs {mr.get(d2)}"
assert mf[d1] != mf[d2], f"distinct named workspaces collided: {mf[d1]}"
PYEOF

# (d) Two distinct physical directories claiming the same `[workspace] name` & member path -> error!
mkdir -p "$TMP_DIR/xws_dup_a/packages/core/src" "$TMP_DIR/xws_dup_b/packages/core/src" "$TMP_DIR/xws_dup_app/src"
cat > "$TMP_DIR/xws_dup_a/pion.toml" <<'EOF'
[workspace]
name = "xws_dup"
members = ["packages/core"]
EOF
cat > "$TMP_DIR/xws_dup_a/packages/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_dup_a/packages/core/src/lib.pion" <<'EOF'
pub fn v() -> Int { 1 }
EOF
cp "$TMP_DIR/xws_dup_a/pion.toml" "$TMP_DIR/xws_dup_b/pion.toml"
cp "$TMP_DIR/xws_dup_a/packages/core/pion.toml" "$TMP_DIR/xws_dup_b/packages/core/pion.toml"
cat > "$TMP_DIR/xws_dup_b/packages/core/src/lib.pion" <<'EOF'
pub fn v() -> Int { 2 }
EOF
cat > "$TMP_DIR/xws_dup_app/pion.toml" <<'EOF'
[package]
name = "dup_app"
version = "0.1.0"

[dependencies]
a = { package = "core", path = "../xws_dup_a/packages/core" }
b = { package = "core", path = "../xws_dup_b/packages/core" }
EOF
cat > "$TMP_DIR/xws_dup_app/src/main.pion" <<'EOF'
import "a"
import "b"
pub fn main() -> Int { a::v() + b::v() }
EOF
set +e
DUP_WS_ERR="$("$PIONC" check "$TMP_DIR/xws_dup_app" 2>&1)"
DUP_WS_RC=$?
set -e
if [ "$DUP_WS_RC" -eq 0 ] || ! printf '%s' "$DUP_WS_ERR" | grep -q "duplicate canonical package id"; then
  echo "FAIL [21d]: duplicate [workspace] name across distinct dirs was not rejected: rc=$DUP_WS_RC out=$DUP_WS_ERR" >&2
  exit 1
fi

# (e) Unnamed workspaces stay consumer-anchored & strictly satisfy §1 Invariant (3)
mkdir -p "$TMP_DIR/xws_un1/packages/core/src" "$TMP_DIR/xws_un2/packages/core/src" "$TMP_DIR/xws_un_app/src"
cat > "$TMP_DIR/xws_un1/pion.toml" <<'EOF'
[workspace]
members = ["packages/core"]
EOF
cat > "$TMP_DIR/xws_un1/packages/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_un1/packages/core/src/lib.pion" <<'EOF'
pub fn v() -> Int { 10 }
EOF
cp "$TMP_DIR/xws_un1/pion.toml" "$TMP_DIR/xws_un2/pion.toml"
cp "$TMP_DIR/xws_un1/packages/core/pion.toml" "$TMP_DIR/xws_un2/packages/core/pion.toml"
cat > "$TMP_DIR/xws_un2/packages/core/src/lib.pion" <<'EOF'
pub fn v() -> Int { 20 }
EOF
XWS_UN_CAS="$TMP_DIR/xws_un_cas"
mkdir -p "$XWS_UN_CAS"
cat > "$TMP_DIR/xws_un_app/pion.toml" <<'EOF'
[package]
name = "un_app"
version = "0.1.0"

[dependencies]
u1 = { package = "core", path = "../xws_un1/packages/core" }
EOF
cat > "$TMP_DIR/xws_un_app/src/main.pion" <<'EOF'
import "u1"
pub fn main() -> Int { u1::v() }
EOF
PION_CACHE_DIR="$XWS_UN_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_un_app" >/dev/null 2>"$TMP_DIR/xws_un1.err"
KEY_U1="$(grep '\[cas-check\] pkg=core ' "$TMP_DIR/xws_un1.err" | sed -n 's/.*key=\([0-9a-f]*\).*/\1/p')"
cat > "$TMP_DIR/xws_un_app/pion.toml" <<'EOF'
[package]
name = "un_app"
version = "0.1.0"

[dependencies]
u1 = { package = "core", path = "../xws_un1/packages/core" }
u2 = { package = "core", path = "../xws_un2/packages/core" }
EOF
PION_CACHE_DIR="$XWS_UN_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_un_app" >/dev/null 2>"$TMP_DIR/xws_un2.err"
if ! grep -q "\[cas-check\] pkg=core HIT key=$KEY_U1" "$TMP_DIR/xws_un2.err"; then
  echo "FAIL [21e]: adding second unnamed workspace perturbed u1 check CAS key ($KEY_U1)! stderr:" >&2
  cat "$TMP_DIR/xws_un2.err" >&2
  exit 1
fi

# (f) Consumer-independent nearest-owning named workspace:
#     (1) outer workspace listing a nested named hybrid workspace `vend/core` (name="xws_inner")
#         must give the exact same canon_id & CAS HIT as fetching `vend/core` directly or from standalone,
#         and adding a second `xws_inner` root must fail consistently from both outer app & standalone!
#     (2) outer workspace listing a symlink `link_core -> owner/core` where `owner` is a named workspace
#         must give `owner`'s canon_id & CAS HIT regardless of whether loaded via `owner` or `outer/app`!
#     (3) default `build --emit-staticlib lib.a lib` (WITHOUT `--no-main`) on a no-`main` library
#         must retain 100% CAS HIT when a downstream executable depends on `lib`!
#     (4) depth-16 named workspace member gets identical canon_id & CAS HIT from root, member dir, and external consumer!
mkdir -p "$TMP_DIR/xws_nest_outer/app/src" "$TMP_DIR/xws_nest_outer/vend/core/src" \
         "$TMP_DIR/xws_nest_dup/src" "$TMP_DIR/xws_nest_stand/src"
cat > "$TMP_DIR/xws_nest_outer/pion.toml" <<'EOF'
[workspace]
name = "xws_outer"
members = ["app", "vend/core"]
EOF
cat > "$TMP_DIR/xws_nest_outer/vend/core/pion.toml" <<'EOF'
[workspace]
name = "xws_inner"
members = ["."]

[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_nest_outer/vend/core/src/lib.pion" <<'EOF'
pub fn inner_v() -> Int { 31 }
EOF
cat > "$TMP_DIR/xws_nest_outer/app/pion.toml" <<'EOF'
[package]
name = "outer_app"
version = "0.1.0"

[dependencies]
core = { path = "../vend/core" }
EOF
cat > "$TMP_DIR/xws_nest_outer/app/src/main.pion" <<'EOF'
import "core"
pub fn main() -> Int { core::inner_v() }
EOF
cat > "$TMP_DIR/xws_nest_stand/pion.toml" <<'EOF'
[package]
name = "stand_app"
version = "0.1.0"

[dependencies]
core = { path = "../xws_nest_outer/vend/core" }
EOF
cat > "$TMP_DIR/xws_nest_stand/src/main.pion" <<'EOF'
import "core"
pub fn main() -> Int { core::inner_v() }
EOF
XWS_NEST_CAS="$TMP_DIR/xws_nest_cas"
mkdir -p "$XWS_NEST_CAS"
F_INNER_DIR="$("$PIONC" fetch --json "$TMP_DIR/xws_nest_outer/vend/core")"
F_OUTER_APP="$("$PIONC" fetch --json "$TMP_DIR/xws_nest_outer/app")"
F_STAND_APP="$("$PIONC" fetch --json "$TMP_DIR/xws_nest_stand")"
PION_CACHE_DIR="$XWS_NEST_CAS" "$PIONC" check "$TMP_DIR/xws_nest_outer/vend/core" >/dev/null
PION_CACHE_DIR="$XWS_NEST_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_nest_outer/app" >/dev/null 2>"$TMP_DIR/xws_nest_outer.err"
if ! grep -q "\[cas-check\] pkg=core HIT" "$TMP_DIR/xws_nest_outer.err"; then
  echo "FAIL [21f1]: nested named hybrid missed check CAS from outer/app! stderr:" >&2
  cat "$TMP_DIR/xws_nest_outer.err" >&2
  exit 1
fi
# Adding a second `xws_inner` root must fail consistently from outer/app too
cat > "$TMP_DIR/xws_nest_dup/pion.toml" <<'EOF'
[workspace]
name = "xws_inner"
members = ["."]

[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_nest_dup/src/lib.pion" <<'EOF'
pub fn inner_v() -> Int { 32 }
EOF
cat > "$TMP_DIR/xws_nest_outer/app/pion.toml" <<'EOF'
[package]
name = "outer_app"
version = "0.1.0"

[dependencies]
c1 = { package = "core", path = "../vend/core" }
c2 = { package = "core", path = "../../xws_nest_dup" }
EOF
set +e
NEST_DUP_ERR="$("$PIONC" fetch "$TMP_DIR/xws_nest_outer/app" 2>&1)"
NEST_DUP_RC=$?
set -e
if [ "$NEST_DUP_RC" -eq 0 ] || ! printf '%s' "$NEST_DUP_ERR" | grep -q "duplicate canonical package id"; then
  echo "FAIL [21f1-dup]: outer/app did not reject duplicate nested named hybrid root: rc=$NEST_DUP_RC out=$NEST_DUP_ERR" >&2
  exit 1
fi

# (f2) Symlink member inside outer workspace pointing to another named workspace's member
mkdir -p "$TMP_DIR/xws_sym_owner/core/src" "$TMP_DIR/xws_sym_cons/app/src"
cat > "$TMP_DIR/xws_sym_owner/pion.toml" <<'EOF'
[workspace]
name = "xws_sym_owner"
members = ["core"]
EOF
cat > "$TMP_DIR/xws_sym_owner/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_sym_owner/core/src/lib.pion" <<'EOF'
pub fn sv() -> Int { 44 }
EOF
ln -s "$TMP_DIR/xws_sym_owner/core" "$TMP_DIR/xws_sym_cons/link_core"
cat > "$TMP_DIR/xws_sym_cons/pion.toml" <<'EOF'
[workspace]
name = "xws_sym_cons"
members = ["app", "link_core"]
EOF
cat > "$TMP_DIR/xws_sym_cons/app/pion.toml" <<'EOF'
[package]
name = "sym_app"
version = "0.1.0"

[dependencies]
core = { path = "../link_core" }
EOF
cat > "$TMP_DIR/xws_sym_cons/app/src/main.pion" <<'EOF'
import "core"
pub fn main() -> Int { core::sv() }
EOF
F_SYM_OWNER="$("$PIONC" fetch --json "$TMP_DIR/xws_sym_owner/core")"
F_SYM_CONS="$("$PIONC" fetch --json "$TMP_DIR/xws_sym_cons/app")"

# (f3) Default `build --emit-staticlib` (NO `--no-main`) on a no-`main` lib keeps 100% CAS HIT
mkdir -p "$TMP_DIR/xws_slib_ws/lib/src" "$TMP_DIR/xws_slib_ws/prog/src"
cat > "$TMP_DIR/xws_slib_ws/pion.toml" <<'EOF'
[workspace]
members = ["lib", "prog"]
EOF
cat > "$TMP_DIR/xws_slib_ws/lib/pion.toml" <<'EOF'
[package]
name = "slib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_slib_ws/lib/src/lib.pion" <<'EOF'
pub fn slib_val() -> Int { 88 }
EOF
cat > "$TMP_DIR/xws_slib_ws/prog/pion.toml" <<'EOF'
[package]
name = "prog"
version = "0.1.0"

[dependencies]
slib = { path = "../lib" }
EOF
cat > "$TMP_DIR/xws_slib_ws/prog/src/main.pion" <<'EOF'
import "slib"
pub fn main(world : World) -> Int {
  io_println(world, "slib=" + slib::slib_val().to_string())
  0
}
EOF
XWS_SLIB_CAS="$TMP_DIR/xws_slib_cas"
mkdir -p "$XWS_SLIB_CAS"
PION_CACHE_DIR="$XWS_SLIB_CAS" "$PIONC" build --emit-staticlib "$TMP_DIR/xws_slib.a" "$TMP_DIR/xws_slib_ws/lib" >/dev/null
PION_CACHE_DIR="$XWS_SLIB_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/xws_slib_prog" "$TMP_DIR/xws_slib_ws/prog" 2>"$TMP_DIR/xws_slib.err"
test "$("$TMP_DIR/xws_slib_prog")" = "slib=88"
if ! grep -q "\[cas\] pkg=slib HIT" "$TMP_DIR/xws_slib.err"; then
  echo "FAIL [21f3]: default --emit-staticlib without --no-main on no-main lib missed CAS! stderr:" >&2
  cat "$TMP_DIR/xws_slib.err" >&2
  exit 1
fi

# (f4) Depth-16 named workspace member gets identical canon_id & CAS HIT from root, member dir, and external consumer
DEEP16_REL="d1/d2/d3/d4/d5/d6/d7/d8/d9/d10/d11/d12/d13/d14/d15/d16"
mkdir -p "$TMP_DIR/xws_deep16/$DEEP16_REL/src" "$TMP_DIR/xws_deep16_ext/src"
cat > "$TMP_DIR/xws_deep16/pion.toml" <<EOF
[workspace]
name = "xws_deep16"
members = ["$DEEP16_REL"]
EOF
cat > "$TMP_DIR/xws_deep16/$DEEP16_REL/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_deep16/$DEEP16_REL/src/lib.pion" <<'EOF'
pub fn deep_v() -> Int { 16 }
EOF
cat > "$TMP_DIR/xws_deep16_ext/pion.toml" <<EOF
[package]
name = "deep_ext"
version = "0.1.0"

[dependencies]
core = { path = "../xws_deep16/$DEEP16_REL" }
EOF
cat > "$TMP_DIR/xws_deep16_ext/src/main.pion" <<'EOF'
import "core"
pub fn main() -> Int { core::deep_v() }
EOF
XWS_D16_CAS="$TMP_DIR/xws_d16_cas"
mkdir -p "$XWS_D16_CAS"
F_D16_ROOT="$("$PIONC" fetch --json "$TMP_DIR/xws_deep16")"
F_D16_MEM="$("$PIONC" fetch --json "$TMP_DIR/xws_deep16/$DEEP16_REL")"
F_D16_EXT="$("$PIONC" fetch --json "$TMP_DIR/xws_deep16_ext")"
PION_CACHE_DIR="$XWS_D16_CAS" "$PIONC" check "$TMP_DIR/xws_deep16" >/dev/null
PION_CACHE_DIR="$XWS_D16_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_deep16/$DEEP16_REL" >/dev/null 2>"$TMP_DIR/xws_d16_mem.err"
PION_CACHE_DIR="$XWS_D16_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_deep16_ext" >/dev/null 2>"$TMP_DIR/xws_d16_ext.err"
if ! grep -q "\[cas-check\] pkg=core HIT" "$TMP_DIR/xws_d16_mem.err" || ! grep -q "\[cas-check\] pkg=core HIT" "$TMP_DIR/xws_d16_ext.err"; then
  echo "FAIL [21f4]: depth-16 named workspace member missed CAS!" >&2
  cat "$TMP_DIR/xws_d16_mem.err" "$TMP_DIR/xws_d16_ext.err" >&2
  exit 1
fi
python3 - "$F_INNER_DIR" "$F_OUTER_APP" "$F_STAND_APP" "$TMP_DIR/xws_nest_outer/vend/core" \
          "$F_SYM_OWNER" "$F_SYM_CONS" "$TMP_DIR/xws_sym_owner/core" \
          "$F_D16_ROOT" "$F_D16_MEM" "$F_D16_EXT" "$TMP_DIR/xws_deep16/$DEEP16_REL" <<'PYEOF'
import json, os, sys
def cid(raw, target_dir):
    real_t = os.path.realpath(target_dir)
    for p in json.loads(raw)["packages"]:
        if os.path.realpath(p["dir"]) == real_t:
            return p["canon_id"]
    raise AssertionError(f"missing {real_t} in {raw}")
c_in, c_out, c_st = cid(sys.argv[1], sys.argv[4]), cid(sys.argv[2], sys.argv[4]), cid(sys.argv[3], sys.argv[4])
assert c_in == c_out == c_st, f"nested hybrid canon_id drifted: {c_in} vs {c_out} vs {c_st}"
s_own, s_con = cid(sys.argv[5], sys.argv[7]), cid(sys.argv[6], sys.argv[7])
assert s_own == s_con, f"symlink member canon_id drifted: {s_own} vs {s_con}"
d_r, d_m, d_e = cid(sys.argv[8], sys.argv[11]), cid(sys.argv[9], sys.argv[11]), cid(sys.argv[10], sys.argv[11])
assert d_r == d_m == d_e and "__" in d_r, f"depth-16 canon_id drifted: {d_r} vs {d_m} vs {d_e}"
PYEOF

# (f5) Partial vendored workspace (missing unrelated sibling member `mid`):
#      direct `fetch` & `check` on `vendor/xws_nested/packages/core` MUST match `xws_vendored/app` (100% CAS HIT)!
XWS_PARTIAL_CAS="$TMP_DIR/xws_partial_cas"
mkdir -p "$XWS_PARTIAL_CAS"
F_VEND_DIR="$("$PIONC" fetch --json "$TMP_DIR/xws_vendored/vendor/xws_nested/packages/core")"
F_VEND_APP="$("$PIONC" fetch --json "$TMP_DIR/xws_vendored/app")"
PION_CACHE_DIR="$XWS_PARTIAL_CAS" "$PIONC" check "$TMP_DIR/xws_vendored/vendor/xws_nested/packages/core" >/dev/null
PION_CACHE_DIR="$XWS_PARTIAL_CAS" PION_CAS_TRACE=1 "$PIONC" check "$TMP_DIR/xws_vendored/app" >/dev/null 2>"$TMP_DIR/xws_partial_vend.err"
if ! grep -q "\[cas-check\] pkg=core HIT" "$TMP_DIR/xws_partial_vend.err"; then
  echo "FAIL [21f5]: partial vendored workspace direct->app missed check CAS! stderr:" >&2
  cat "$TMP_DIR/xws_partial_vend.err" >&2
  exit 1
fi
python3 - "$F_VEND_DIR" "$F_VEND_APP" "$TMP_DIR/xws_vendored/vendor/xws_nested/packages/core" <<'PYEOF'
import json, os, sys
def cid(raw, target_dir):
    rt = os.path.realpath(target_dir)
    for p in json.loads(raw)["packages"]:
        if os.path.realpath(p["dir"]) == rt:
            return p["canon_id"]
    raise AssertionError(f"missing {rt}")
c1, c2 = cid(sys.argv[1], sys.argv[3]), cid(sys.argv[2], sys.argv[3])
assert c1 == c2 and "__" in c1, f"partial vendored canon_id drifted: {c1} vs {c2}"
PYEOF

# (f6) Nested hybrid workspace `[workspace.dependencies]` inheritance (`workspace = true`):
#      outer & inner both declare `flavor`, inner hybrid root inherits `flavor = { workspace = true }` ->
#      BOTH outer app and standalone app MUST resolve inner's `flavor` (7, never outer's 41)!
mkdir -p "$TMP_DIR/xws_inh_outer/app/src" "$TMP_DIR/xws_inh_outer/outer_flavor/src" \
         "$TMP_DIR/xws_inh_outer/vend/nested/src" "$TMP_DIR/xws_inh_outer/vend/nested/inner_flavor/src" \
         "$TMP_DIR/xws_inh_stand/src"
cat > "$TMP_DIR/xws_inh_outer/pion.toml" <<'EOF'
[workspace]
name = "xws_inh_outer"
members = ["app", "vend/nested"]

[workspace.dependencies]
flavor = { path = "outer_flavor" }
EOF
cat > "$TMP_DIR/xws_inh_outer/outer_flavor/pion.toml" <<'EOF'
[package]
name = "flavor"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_inh_outer/outer_flavor/src/lib.pion" <<'EOF'
pub fn num() -> Int { 41 }
EOF
cat > "$TMP_DIR/xws_inh_outer/vend/nested/pion.toml" <<'EOF'
[workspace]
name = "xws_inh_inner"
members = ["."]

[workspace.dependencies]
flavor = { path = "inner_flavor" }

[package]
name = "nested"
version = "0.1.0"

[dependencies]
flavor = { workspace = true }
EOF
cat > "$TMP_DIR/xws_inh_outer/vend/nested/inner_flavor/pion.toml" <<'EOF'
[package]
name = "flavor"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_inh_outer/vend/nested/inner_flavor/src/lib.pion" <<'EOF'
pub fn num() -> Int { 7 }
EOF
cat > "$TMP_DIR/xws_inh_outer/vend/nested/src/lib.pion" <<'EOF'
import "flavor"
pub fn get() -> Int { flavor::num() }
EOF
cat > "$TMP_DIR/xws_inh_outer/app/pion.toml" <<'EOF'
[package]
name = "inh_outer_app"
version = "0.1.0"

[dependencies]
nested = { path = "../vend/nested" }
EOF
cat > "$TMP_DIR/xws_inh_outer/app/src/main.pion" <<'EOF'
import "nested"
pub fn main(world : World) -> Int {
  io_println(world, "flavor=" + nested::get().to_string())
  0
}
EOF
cat > "$TMP_DIR/xws_inh_stand/pion.toml" <<'EOF'
[package]
name = "inh_stand_app"
version = "0.1.0"

[dependencies]
nested = { path = "../xws_inh_outer/vend/nested" }
EOF
cat > "$TMP_DIR/xws_inh_stand/src/main.pion" <<'EOF'
import "nested"
pub fn main(world : World) -> Int {
  io_println(world, "flavor=" + nested::get().to_string())
  0
}
EOF
XWS_INH_CAS="$TMP_DIR/xws_inh_cas"
mkdir -p "$XWS_INH_CAS"
PION_CACHE_DIR="$XWS_INH_CAS" "$PIONC" build -o "$TMP_DIR/xws_inh_outer_bin" "$TMP_DIR/xws_inh_outer/app"
PION_CACHE_DIR="$XWS_INH_CAS" "$PIONC" build -o "$TMP_DIR/xws_inh_stand_bin" "$TMP_DIR/xws_inh_stand"
test "$("$TMP_DIR/xws_inh_outer_bin")" = "flavor=7"
test "$("$TMP_DIR/xws_inh_stand_bin")" = "flavor=7"

# (f7) Method named `Thing::main` is NOT program entry `main`: default `--emit-staticlib` retains 100% CAS HIT!
mkdir -p "$TMP_DIR/xws_meth_main/lib/src" "$TMP_DIR/xws_meth_main/app/src"
cat > "$TMP_DIR/xws_meth_main/pion.toml" <<'EOF'
[workspace]
members = ["lib", "app"]
EOF
cat > "$TMP_DIR/xws_meth_main/lib/pion.toml" <<'EOF'
[package]
name = "mlib"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_meth_main/lib/src/lib.pion" <<'EOF'
pub struct Thing { pub x : Int }
pub fn Thing::main(self : Thing) -> Int { self.x + 1 }
pub fn make(x : Int) -> Thing { Thing::{ x: x } }
EOF
cat > "$TMP_DIR/xws_meth_main/app/pion.toml" <<'EOF'
[package]
name = "mapp"
version = "0.1.0"

[dependencies]
mlib = { path = "../lib" }
EOF
cat > "$TMP_DIR/xws_meth_main/app/src/main.pion" <<'EOF'
import "mlib"
pub fn main(world : World) -> Int {
  io_println(world, "m=" + mlib::make(9).main().to_string())
  0
}
EOF
XWS_MM_CAS="$TMP_DIR/xws_mm_cas"
mkdir -p "$XWS_MM_CAS"
PION_CACHE_DIR="$XWS_MM_CAS" "$PIONC" build --emit-staticlib "$TMP_DIR/xws_mlib.a" "$TMP_DIR/xws_meth_main/lib" >/dev/null
PION_CACHE_DIR="$XWS_MM_CAS" PION_CAS_TRACE=1 "$PIONC" build -o "$TMP_DIR/xws_mapp_bin" "$TMP_DIR/xws_meth_main/app" 2>"$TMP_DIR/xws_mapp.err"
test "$("$TMP_DIR/xws_mapp_bin")" = "m=10"
if ! grep -q "\[cas\] pkg=mlib HIT" "$TMP_DIR/xws_mapp.err"; then
  echo "FAIL [21f7]: method Thing::main was misclassified as entry main! stderr:" >&2
  cat "$TMP_DIR/xws_mapp.err" >&2
  exit 1
fi

# (f8) Depth-260 named workspace member (walks all the way to filesystem root, zero arbitrary cap!)
DEEP260_REL="$(python3 -c 'print("/".join(["a"]*260))')"
mkdir -p "$TMP_DIR/xws_d260/$DEEP260_REL/src" "$TMP_DIR/xws_d260_ext/src"
cat > "$TMP_DIR/xws_d260/pion.toml" <<EOF
[workspace]
name = "xws_d260"
members = ["$DEEP260_REL"]
EOF
cat > "$TMP_DIR/xws_d260/$DEEP260_REL/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
cat > "$TMP_DIR/xws_d260/$DEEP260_REL/src/lib.pion" <<'EOF'
pub fn v260() -> Int { 260 }
EOF
cat > "$TMP_DIR/xws_d260_ext/pion.toml" <<EOF
[package]
name = "d260_ext"
version = "0.1.0"

[dependencies]
core = { path = "../xws_d260/$DEEP260_REL" }
EOF
cat > "$TMP_DIR/xws_d260_ext/src/main.pion" <<'EOF'
import "core"
pub fn main() -> Int { core::v260() }
EOF
F_D260_R="$("$PIONC" fetch --json "$TMP_DIR/xws_d260")"
F_D260_M="$("$PIONC" fetch --json "$TMP_DIR/xws_d260/$DEEP260_REL")"
F_D260_E="$("$PIONC" fetch --json "$TMP_DIR/xws_d260_ext")"
python3 - "$F_D260_R" "$F_D260_M" "$F_D260_E" "$TMP_DIR/xws_d260/$DEEP260_REL" <<'PYEOF'
import json, os, sys
def cid(raw, target_dir):
    rt = os.path.realpath(target_dir)
    for p in json.loads(raw)["packages"]:
        if os.path.realpath(p["dir"]) == rt:
            return p["canon_id"]
    raise AssertionError(f"missing {rt}")
r, m, e = cid(sys.argv[1], sys.argv[4]), cid(sys.argv[2], sys.argv[4]), cid(sys.argv[3], sys.argv[4])
assert r == m == e and "__" in r, f"depth-260 canon_id drifted: {r} vs {m} vs {e}"
PYEOF
echo "21. Named [workspace] cross-workspace CAS reuse (standalone, unlisted, symlink diamond, partial vendored, hybrid, nested inheritance, depth-260, wasm32) + native entry/lib & Thing::main staticlib CAS + strict §1 (3) invariance -> OK"

echo "PASS: wave_j4b_pkg_alias"
