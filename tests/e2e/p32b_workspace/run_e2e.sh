#!/bin/sh
# P32-B E2E: multi-package virtual [workspace], [workspace.dependencies] (path + git+subdir),
# { workspace = true } inheritance, shared root pion.lock, full CLI integration
# (fetch/check/fmt/test/query/doc/build/run), sub-package upward discovery, and negative checks.
set -eu
. "$(dirname -- "$0")/../lib.sh"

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

workspace_cases() {
# 1. Create a local git repository with a `crates/ext_math` subdir package.
EXT_REPO="$TMP_DIR/ext_repo"
mkdir -p "$EXT_REPO/crates/ext_math/src"
wf > "$EXT_REPO/crates/ext_math/pion.toml" <<'EOF'
[package]
name = "ext_math"
version = "0.1.0"
EOF
wf > "$EXT_REPO/crates/ext_math/src/lib.pion" <<'EOF'
pub fn triple(x : Int) -> Int {
  x * 3
}
EOF
git_fixture_init "$EXT_REPO"
git -C "$EXT_REPO" add .
git -C "$EXT_REPO" -c user.name="pion-test" -c user.email="pion-test@example.com" commit -q -m "init ext_math"
EXT_REV="$(git -C "$EXT_REPO" rev-parse HEAD)"

# 1b. Second local git repo `ext_aux` declared only in [workspace.dependencies]
# (NOT depended on by `cmd/app`) to guard against partial member loads pruning
# sibling entries from the shared root pion.lock.
AUX_REPO="$TMP_DIR/ext_aux_repo"
mkdir -p "$AUX_REPO/src"
wf > "$AUX_REPO/pion.toml" <<'EOF'
[package]
name = "ext_aux"
version = "0.1.0"
EOF
wf > "$AUX_REPO/src/lib.pion" <<'EOF'
pub fn bump(x : Int) -> Int {
  x + 100
}
EOF
git_fixture_init "$AUX_REPO"
git -C "$AUX_REPO" add .
git -C "$AUX_REPO" -c user.name="pion-test" -c user.email="pion-test@example.com" commit -q -m "init ext_aux"
AUX_REV="$(git -C "$AUX_REPO" rev-parse HEAD)"

# A path dependency introduces an unlocked git alias. Check both modes before
# populating the lock and checkout, then reuse them with fetching disabled.
ENTRY="$TMP_DIR/entry"
mkdir -p "$ENTRY/src" "$ENTRY/mid/src"
wf > "$ENTRY/pion.toml" <<'EOF'
[package]
name = "entry"
version = "0.1.0"
[dependencies]
mid = { path = "mid" }
EOF
wf > "$ENTRY/mid/pion.toml" <<EOF
[package]
name = "mid"
version = "0.1.0"
[dependencies]
dep = { package = "ext_aux", git = "file://$AUX_REPO", rev = "$AUX_REV" }
EOF
wf > "$ENTRY/src/lib.pion" <<'EOF'
import "mid" as mid
pub fn value() -> Int { mid::value() }
EOF
wf > "$ENTRY/mid/src/lib.pion" <<'EOF'
import "dep" as dep
pub fn value() -> Int { dep::bump(1) }
EOF
# Verify the exact text and JSON message, including the original dependency chain.
check_lock_error() {
  for mode in --locked --offline; do
    if [ "$1" = extra ]; then
      if [ "$mode" = --locked ]; then
        msg="pion.lock is out of date (run without --locked to update $ENTRY/pion.lock)"
      else
        msg="pion.lock would be modified in --offline mode ($ENTRY/pion.lock)"
      fi
    else
      msg='git dependency `dep` is not locked in pion.lock'
      if [ "$mode" = --locked ]; then
        msg="$msg (re-run without --locked to update $ENTRY/pion.lock"
      else
        msg="$msg and --offline prevents fetching (lockfile: $ENTRY/pion.lock"
      fi
      msg="$msg; required by entry -> mid -> dep)"
    fi
    msg="$msg; $1: $2"
    for opt in '' --json; do
      rc=0
      err=$("$PIONC" check "$mode" $opt "$ENTRY" 2>&1) || rc=$?
      want="error: $msg"
      if [ "$opt" = --json ]; then
        want="{\"ok\":false,\"error\":\"$msg\"}"
      fi
      [ "$rc" = 1 ] && [ "$err" = "$want" ] || {
        echo "FAIL: check $mode $opt expected $want, got rc=$rc $err" >&2
        exit 1
      }
    done
  done
}
check_lock_error missing ext_aux
"$PIONC" fetch "$ENTRY" >/dev/null
"$PIONC" check --locked --offline "$ENTRY" >/dev/null
cp "$ENTRY/pion.lock" "$ENTRY/original.lock"
sed 's/^git = .*/git = "file:\/\/other"/' "$ENTRY/original.lock" > "$ENTRY/pion.lock"
check_lock_error changed ext_aux
cp "$ENTRY/original.lock" "$ENTRY/pion.lock"
# Extra package names are sorted and counted once, even with duplicate entries.
for name in zeta beta alpha gamma eta delta beta; do
  wf >> "$ENTRY/pion.lock" <<EOF
[[package]]
name = "$name"
git = "file://other"
rev = "$AUX_REV"
EOF
done
check_lock_error extra 'alpha, beta, delta, eta, gamma (+1 more)'
mv "$ENTRY/original.lock" "$ENTRY/pion.lock"

# A --locked load that resolves [dev-dependencies] points at a refresh that
# locks them too: a plain `pionc check` (which never resolves them) does not.
DEVP="$TMP_DIR/devpkg"
mkdir -p "$DEVP/src"
wf > "$DEVP/pion.toml" <<EOF
[package]
name = "devpkg"
version = "0.1.0"
[dev-dependencies]
auxd = { package = "ext_aux", git = "file://$AUX_REPO", rev = "$AUX_REV" }
EOF
wf > "$DEVP/src/lib.pion" <<'EOF'
pub fn one() -> Int { 1 }
EOF
wf > "$DEVP/src/lib_test.pion" <<'EOF'
import "auxd" as auxd
test "aux" {
  debug_assert(auxd::bump(one()) == 101, "aux")
}
EOF
dev_hint='(run `pionc fetch` or `pionc check --include-tests` without --locked to lock dev-dependencies and update'
# check_dev_lock_error <modes> <message prefix> <pionc args...>: exit 1, the
# refresh hint right after the prefix, in each of <modes> (text, --json).
check_dev_lock_error() {
  modes="$1"
  want="$2 $dev_hint $DEVP/pion.lock"
  shift 2
  for opt in $modes; do
    [ "$opt" != text ] || opt=''
    rc=0
    err=$("$PIONC" "$@" $opt "$DEVP" 2>&1) || rc=$?
    case "$opt:$err" in
      ":error: $want"* | "--json:{\"ok\":false,\"error\":\"$want"*) ;;
      *) rc="$rc (unexpected message)" ;;
    esac
    [ "$rc" = 1 ] || {
      echo "FAIL: $* $opt expected rc=1 and $want, got rc=$rc $err" >&2
      exit 1
    }
  done
}
"$PIONC" check "$DEVP" >/dev/null
check_dev_lock_error 'text --json' 'git dependency `auxd` is not locked in pion.lock' check --include-tests --locked
check_dev_lock_error 'text --json' 'git dependency `auxd` is not locked in pion.lock' test --locked
# `pionc fetch --json` reports a failed load as a JSON object on stdout too.
check_dev_lock_error 'text --json' 'git dependency `auxd` is not locked in pion.lock' fetch --locked
"$PIONC" check --include-tests "$DEVP" >/dev/null
"$PIONC" check --locked --include-tests "$DEVP" >/dev/null
"$PIONC" test --locked --offline "$DEVP" >/dev/null
cp "$DEVP/pion.lock" "$DEVP/original.lock"
wf >> "$DEVP/pion.lock" <<EOF
[[package]]
name = "zeta"
git = "file://other"
rev = "$AUX_REV"
EOF
check_dev_lock_error 'text --json' 'pion.lock is out of date' check --include-tests --locked
mv "$DEVP/original.lock" "$DEVP/pion.lock"
"$PIONC" fetch --locked "$DEVP" >/dev/null
mkdir -p "$TMP_DIR/no_manifest"
rc=0
NOMF_OUT=$("$PIONC" fetch --json "$TMP_DIR/no_manifest" 2>/dev/null) || rc=$?
[ "$rc" = 1 ] && [ "$NOMF_OUT" = "{\"ok\":false,\"error\":\"no pion.toml in $TMP_DIR/no_manifest\"}" ] || {
  echo "FAIL: fetch --json without pion.toml: rc=$rc $NOMF_OUT" >&2
  exit 1
}

# 2. Build a virtual multi-package workspace: packages/core, packages/ui, cmd/app.
WS="$TMP_DIR/ws"
mkdir -p "$WS/packages/core/src" "$WS/packages/ui/src" "$WS/cmd/app/src"

wf > "$WS/pion.toml" <<EOF
[workspace]
members = [
  "packages/*",
  "cmd/*",
]

[workspace.dependencies]
core = { path = "packages/core" }
ui = { path = "packages/ui" }
ext_math = { git = "file://$EXT_REPO", rev = "$EXT_REV", subdir = "crates/ext_math" }
ext_aux = { git = "file://$AUX_REPO", rev = "$AUX_REV" }
EOF

wf > "$WS/packages/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"

[dependencies]
ext_math = { workspace = true }
EOF
wf > "$WS/packages/core/src/lib.pion" <<'EOF'
import "ext_math" as ext_math

pub fn compute(x : Int) -> Int {
  ext_math::triple(x) + 1
}
EOF
wf > "$WS/packages/core/core_test.pion" <<'EOF'
test "core compute" {
  debug_assert(compute(10) == 31, "compute")
}
EOF

wf > "$WS/packages/ui/pion.toml" <<'EOF'
[package]
name = "ui"
version = "0.1.0"

[dependencies]
core = { workspace = true }
EOF
wf > "$WS/packages/ui/src/lib.pion" <<'EOF'
import "core" as core

pub fn render_score(x : Int) -> String {
  "score=" + core::compute(x).to_string()
}
EOF
wf > "$WS/packages/ui/ui_test.pion" <<'EOF'
test "ui render" {
  debug_assert(render_score(10) == "score=31", "render")
}
EOF

wf > "$WS/cmd/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ui = { workspace = true }
core = { workspace = true }
ext_math = { workspace = true }
EOF
wf > "$WS/cmd/app/src/main.pion" <<'EOF'
import "ui" as ui
import "ext_math" as ext_math

pub fn main(world : World) -> Int {
  io_println(world, ui::render_score(10) + " raw=" + ext_math::triple(7).to_string())
  0
}
EOF
wf > "$WS/cmd/app/app_test.pion" <<'EOF'
import "ui" as ui

test "app wiring" {
  debug_assert(ui::render_score(5) == "score=16", "app")
}
EOF

# 3. Root-level commands with NO path argument (default ".").
FETCH_OUT="$(cd "$WS" && "$PIONC" fetch --json)"
printf '%s' "$FETCH_OUT" | grep -q '"ok":true' || {
  echo "FAIL: pionc fetch --json failed: $FETCH_OUT" >&2
  exit 1
}
printf '%s' "$FETCH_OUT" | grep -q '"name":"ext_math"' || {
  echo "FAIL: pionc fetch --json missing ext_math: $FETCH_OUT" >&2
  exit 1
}
if [ ! -f "$WS/pion.lock" ]; then
  echo "FAIL: expected shared root pion.lock at $WS/pion.lock" >&2
  exit 1
fi
grep -q 'name = "ext_math"' "$WS/pion.lock" && grep -q 'name = "ext_aux"' "$WS/pion.lock" || {
  echo "FAIL: root pion.lock missing ext_math or ext_aux after fetch" >&2
  cat "$WS/pion.lock" >&2
  exit 1
}

CHECK_OUT="$(cd "$WS" && "$PIONC" check --json)"
printf '%s' "$CHECK_OUT" | grep -q '"ok":true' || {
  echo "FAIL: pionc check --json at ws root failed: $CHECK_OUT" >&2
  exit 1
}

FMT_OUT="$(cd "$WS" && "$PIONC" fmt --check --json)"
printf '%s' "$FMT_OUT" | grep -q '"ok":true' || {
  echo "FAIL: pionc fmt --check at ws root failed: $FMT_OUT" >&2
  exit 1
}

TEST_OUT="$(cd "$WS" && "$PIONC" test --json)"
printf '%s' "$TEST_OUT" | grep -q '"ok":true' || {
  echo "FAIL: pionc test --json at ws root failed: $TEST_OUT" >&2
  exit 1
}
printf '%s' "$TEST_OUT" | grep -q '"passed":3,"failed":0' || {
  echo "FAIL: expected 3/3 passed across workspace members: $TEST_OUT" >&2
  exit 1
}

TEST_UI="$(cd "$WS" && "$PIONC" test --json --package ui)"
printf '%s' "$TEST_UI" | grep -q '"ok":true' && printf '%s' "$TEST_UI" | grep -q '"passed":1,"failed":0' || {
  echo "FAIL: pionc test --package ui failed: $TEST_UI" >&2
  exit 1
}

DEPS_OUT="$(cd "$WS" && "$PIONC" query deps)"
printf '%s' "$DEPS_OUT" | grep -q '"name":"app"' && printf '%s' "$DEPS_OUT" | grep -q '"name":"ext_math"' || {
  echo "FAIL: pionc query deps at ws root failed: $DEPS_OUT" >&2
  exit 1
}

DOC_OUT="$(cd "$WS" && "$PIONC" doc --json)"
printf '%s' "$DOC_OUT" | grep -q '"compute"' && printf '%s' "$DOC_OUT" | grep -q '"render_score"' || {
  echo "FAIL: pionc doc --json at ws root failed: $DOC_OUT" >&2
  exit 1
}

DOC_PKG_OUT="$(cd "$WS" && "$PIONC" doc -p ui --json)"
printf '%s' "$DOC_PKG_OUT" | grep -q '"name":"ui"' && printf '%s' "$DOC_PKG_OUT" | grep -q '"render_score"' && ! printf '%s' "$DOC_PKG_OUT" | grep -q '"name":"app"' || {
  echo "FAIL: pionc doc -p ui --json failed: $DOC_PKG_OUT" >&2
  exit 1
}

DOC_FLT_OUT="$(cd "$WS" && "$PIONC" doc --filter RENDER_SCORE)"
printf '%s' "$DOC_FLT_OUT" | grep -q 'package ui' && printf '%s' "$DOC_FLT_OUT" | grep -q 'render_score' && ! printf '%s' "$DOC_FLT_OUT" | grep -q 'package ext_math' || {
  echo "FAIL: pionc doc --filter failed: $DOC_FLT_OUT" >&2
  exit 1
}

DOC_UNK_OUT="$(cd "$WS" && "$PIONC" doc -p no_such_pkg --json 2>&1 || true)"
if (cd "$WS" && "$PIONC" doc -p no_such_pkg --json >/dev/null 2>&1) || ! printf '%s' "$DOC_UNK_OUT" | grep -q '"code":"E_UNKNOWN_PACKAGE"'; then
  echo "FAIL: pionc doc -p no_such_pkg should fail with E_UNKNOWN_PACKAGE: $DOC_UNK_OUT" >&2
  exit 1
fi
DOC_MISS_VAL="$(cd "$WS" && "$PIONC" doc -p --json 2>&1 || true)"
if (cd "$WS" && "$PIONC" doc -p --json >/dev/null 2>&1) || ! printf '%s' "$DOC_MISS_VAL" | grep -q 'requires a value'; then
  echo "FAIL: pionc doc -p --json should fail requiring a value: $DOC_MISS_VAL" >&2
  exit 1
fi
DOC_FLT_MISS="$(cd "$WS" && "$PIONC" doc --filter --json 2>&1 || true)"
if (cd "$WS" && "$PIONC" doc --filter --json >/dev/null 2>&1) || ! printf '%s' "$DOC_FLT_MISS" | grep -q 'requires a value'; then
  echo "FAIL: pionc doc --filter --json should fail requiring a value: $DOC_FLT_MISS" >&2
  exit 1
fi
DOC_FLT_TYPO="$(cd "$WS" && "$PIONC" doc --filter --jsno . 2>&1 || true)"
if (cd "$WS" && "$PIONC" doc --filter --jsno . >/dev/null 2>&1) || ! printf '%s' "$DOC_FLT_TYPO" | grep -q 'requires a value'; then
  echo "FAIL: pionc doc --filter --jsno . should fail requiring a value: $DOC_FLT_TYPO" >&2
  exit 1
fi
DOC_FLT_RET="$(cd "$WS" && "$PIONC" doc --filter '-> Int')"
printf '%s' "$DOC_FLT_RET" | grep -q 'fn compute(x: Int) -> Int' && printf '%s' "$DOC_FLT_RET" | grep -q 'fn triple(x: Int) -> Int' || {
  echo "FAIL: pionc doc --filter '-> Int' should match return type: $DOC_FLT_RET" >&2
  exit 1
}

# 2-hop chained `pub use` target_sig resolution + `///` doc comment inheritance + `-p` / `--filter`
DOC_WS="$TMP_DIR/doc_reexport_ws"
mkdir -p "$DOC_WS/seq/src" "$DOC_WS/col/src" "$DOC_WS/app/src"
wf > "$DOC_WS/seq/pion.toml" <<'EOF'
[package]
name = "seq"
version = "0.1.0"
EOF
wf > "$DOC_WS/seq/src/lib.pion" <<'EOF'
///|
/// Removes element at index preserving order.
/// Panics if out of bounds.
pub fn arr_remove[T](xs : Array[T], i : Int) -> T {
  xs[i]
}
EOF
wf > "$DOC_WS/col/pion.toml" <<'EOF'
[package]
name = "col"
version = "0.1.0"

[dependencies]
seq = { path = "../seq" }
EOF
wf > "$DOC_WS/col/src/lib.pion" <<'EOF'
import "seq"
pub use seq::arr_remove
EOF
wf > "$DOC_WS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
col = { path = "../col" }
EOF
wf > "$DOC_WS/app/src/main.pion" <<'EOF'
import "col"
pub use col::arr_remove as remove_item
fn main(world : World) -> Int {
  let _ = world
  0
}
EOF
DOC_RE_TXT="$("$PIONC" doc -p app "$DOC_WS/app")"
printf '%s' "$DOC_RE_TXT" | grep -q 'pub use col::arr_remove as remove_item  // -> fn arr_remove\[T\](xs: Array\[T\], i: Int) -> T | Removes element at index preserving order\.' || {
  echo "FAIL: pionc doc -p app chained pub use text failed: $DOC_RE_TXT" >&2
  exit 1
}
DOC_RE_JSON="$("$PIONC" doc -p col --json "$DOC_WS/app")"
printf '%s' "$DOC_RE_JSON" | grep -q '"target_sig":"fn arr_remove\[T\](xs: Array\[T\], i: Int) -> T"' && printf '%s' "$DOC_RE_JSON" | grep -q '"doc":"Removes element at index preserving order."' || {
  echo "FAIL: pionc doc -p col --json failed: $DOC_RE_JSON" >&2
  exit 1
}
DOC_RE_FLT="$("$PIONC" doc --filter PRESERVING "$DOC_WS/app")"
printf '%s' "$DOC_RE_FLT" | grep -q 'package seq' && printf '%s' "$DOC_RE_FLT" | grep -q 'package col' && printf '%s' "$DOC_RE_FLT" | grep -q 'package app' || {
  echo "FAIL: pionc doc --filter PRESERVING failed: $DOC_RE_FLT" >&2
  exit 1
}

APP_BIN="$TMP_DIR/app_bin"
(cd "$WS" && "$PIONC" build --package app -o "$APP_BIN")
BIN_OUT="$("$APP_BIN")"
if [ "$BIN_OUT" != "score=31 raw=21" ]; then
  echo "FAIL: built app output mismatch: '$BIN_OUT'" >&2
  exit 1
fi
grep -q 'name = "ext_aux"' "$WS/pion.lock" || {
  echo "FAIL: pionc build --package app pruned sibling ext_aux from root pion.lock" >&2
  cat "$WS/pion.lock" >&2
  exit 1
}

# `pionc diag native-size` on the built multi-package native binary (ELF64 / Mach-O64)
NS_JSON="$("$PIONC" diag native-size "$APP_BIN" --top 10 --json)"
python3 -S -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
assert d["format"] in ("elf64", "macho64"), d
assert d["total_bytes"] > 0 and d["text_bytes"] > 0, d
assert d["attributed_code_bytes"] > 0 and d["attributed_code_bytes"] <= d["text_bytes"], d
assert "init_consts_body_bytes" in d and "init_consts_body_fns" in d, d
assert "top_init_consts_bodies" in d, d
# Single report keeps raw canonical package IDs verbatim with `base_name` for __<8hex> pkgs
for want in ("ext_math", "core", "ui"):
    matched = [p for p in d["packages"] if p["pkg"] == want or p.get("base_name") == want]
    assert len(matched) == 1 and matched[0]["code_bytes"] > 0, (want, d["packages"])
assert len(d["sections"]) > 0 and len(d["top_symbols"]) > 0, d
assert len(d["top_symbols"]) <= 10, len(d["top_symbols"])
' "$NS_JSON"
NS_DIFF="$("$PIONC" diag native-size "$APP_BIN" --diff "$APP_BIN" --top 0 --json)"
python3 -S -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["top_symbols"] == [], d
assert d["diff"]["delta_total_bytes"] == 0 and d["diff"]["delta_text_bytes"] == 0, d["diff"]
assert d["diff"]["delta_init_consts_body_bytes"] == 0, d["diff"]
assert d["diff"]["packages"] == [] and d["diff"]["top_symbol_changes"] == [], d["diff"]
' "$NS_DIFF"

# Real modify-dep + git-rev-change (keeping revless canon_id stable) + rebuild --diff test
WS_V2="$TMP_DIR/ws_v2"
cp -R "$WS" "$WS_V2"
wf > "$EXT_REPO/crates/ext_math/src/lib.pion" <<'EOF'
pub fn triple(x : Int) -> Int {
  let a = x * 3
  let b = a + x - x
  if b > 1000000 { b + 1 } else if b < -1000000 { b - 1 } else { b }
}
EOF
git -C "$EXT_REPO" add .
git -C "$EXT_REPO" -c user.name="pion-test" -c user.email="pion-test@example.com" commit -q -m "grow ext_math::triple"
EXT_REV2="$(git -C "$EXT_REPO" rev-parse HEAD)"
sed "s/$EXT_REV/$EXT_REV2/g" "$WS/pion.toml" > "$WS_V2/pion.toml"
rm -f "$WS_V2/pion.lock"
APP_BIN_V2="$TMP_DIR/app_bin_v2"
(cd "$WS_V2" && "$PIONC" build --package app -o "$APP_BIN_V2")
NS_DIFF2="$("$PIONC" diag native-size "$APP_BIN_V2" --diff "$APP_BIN" --top 10 --json)"
python3 -S -c '
import json, sys
old_d = json.loads(sys.argv[1])
new_d = json.loads(sys.argv[2])
assert new_d["ok"] is True, new_d
old_em = [p for p in old_d["packages"] if p.get("base_name") == "ext_math"][0]
new_em = [p for p in new_d["packages"] if p.get("base_name") == "ext_math"][0]
# Single-rev git bump keeps revless canon_id stable across revisions.
assert old_em["pkg"] == new_em["pkg"], (old_em, new_em)
diff_pkgs = {p["pkg"]: p for p in new_d["diff"]["packages"]}
em_key = new_em["pkg"]
assert em_key in diff_pkgs, diff_pkgs
assert diff_pkgs[em_key]["old_bytes"] == old_em["code_bytes"], diff_pkgs[em_key]
assert diff_pkgs[em_key]["new_bytes"] == new_em["code_bytes"], diff_pkgs[em_key]
assert diff_pkgs[em_key]["delta_bytes"] == new_em["code_bytes"] - old_em["code_bytes"], diff_pkgs[em_key]
assert diff_pkgs[em_key]["old_bytes"] > 0 and diff_pkgs[em_key]["delta_bytes"] > 0, diff_pkgs[em_key]
sym_changes = {s["name"]: s for s in new_d["diff"]["top_symbol_changes"]}
fn_key = em_key + "::fn_triple"
assert fn_key in sym_changes, sym_changes
assert sym_changes[fn_key]["old_bytes"] > 0 and sym_changes[fn_key]["delta_bytes"] > 0, sym_changes[fn_key]
' "$NS_JSON" "$NS_DIFF2"

# Synthetic ELF64 adversarial checks: overlapping/nested aliases, bucket classification, UTF-8 sanitization, -h --json
python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
import json, os, struct, subprocess, sys
pionc, tmp = sys.argv[1], sys.argv[2]
def make_elf(syms, text_size=0x300):
    shstr = b"\0.text\0.symtab\0.strtab\0.shstrtab\0"
    strtab = b"\0"; symtab = b"\0" * 24
    for (nm, val, sz, bind) in syms:
        o = len(strtab); strtab += nm + b"\0"
        symtab += struct.pack("<IBBHQQ", o, (bind << 4) | 2, 0, 1, val, sz)
    body = bytearray(64)
    text_off = len(body); body += b"\xcc" * text_size
    st_off = len(body); body += symtab
    str_off = len(body); body += strtab
    shs_off = len(body); body += shstr
    while len(body) % 8: body += b"\0"
    shoff = len(body)
    sh = [
        struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
        struct.pack("<IIQQQQIIQQ", 1, 1, 6, 0x400000, text_off, text_size, 0, 0, 16, 0),
        struct.pack("<IIQQQQIIQQ", 7, 2, 0, 0, st_off, len(symtab), 3, 1, 8, 24),
        struct.pack("<IIQQQQIIQQ", 15, 3, 0, 0, str_off, len(strtab), 0, 0, 1, 0),
        struct.pack("<IIQQQQIIQQ", 23, 3, 0, 0, shs_off, len(shstr), 0, 0, 1, 0),
    ]
    body += b"".join(sh)
    hdr = bytearray(b"\x7fELF" + bytes([2, 1, 1]) + b"\0" * 9)
    hdr += struct.pack("<HHIQQQIHHHHHH", 2, 62, 1, 0x400000, 0, shoff, 0, 64, 56, 0, 64, len(sh), 4)
    body[0:64] = hdr
    return bytes(body)

T = 0x400000
p = os.path.join(tmp, "adv_overlap_buckets.elf")
with open(p, "wb") as f:
    f.write(make_elf([
        (b"pion_fn_a", T, 0x100, 1),
        (b"a_alias", T, 0x100, 1),
        (b"a_short", T, 0x60, 0),
        (b"a_inner", T + 0x40, 0x20, 0),
        (b"pion_drop_struct_ui_Foo", T + 0x100, 0x40, 1),
        (b"pion_drop_worklist_drain", T + 0x140, 0x40, 1),
        (b"pion_freeze_children", T + 0x180, 0x40, 1),
        (b"\xff\xfe_bad_utf8", T + 0x1c0, 0x40, 1),
    ], text_size=0x200))
out = subprocess.check_output([pionc, "diag", "native-size", p, "--json", "--top", "20"])
d = json.loads(out.decode("utf-8"))
assert d["ok"] is True and d["text_bytes"] == 0x200 and d["attributed_code_bytes"] == 0x200, d
by_name = {s["name"]: s for s in d["top_symbols"]}
assert by_name["pion_fn_a"]["pkg"] == "<root>" and by_name["pion_fn_a"]["bytes"] == 0x100, by_name
assert by_name["pion_drop_struct_ui_Foo"]["pkg"] == "<synthetic>", by_name
assert by_name["pion_drop_worklist_drain"]["pkg"] == "<runtime>", by_name
assert by_name["pion_freeze_children"]["pkg"] == "<runtime>", by_name
assert "\ufffd\ufffd_bad_utf8" in by_name and by_name["\ufffd\ufffd_bad_utf8"]["pkg"] == "<external>", by_name
h_out = subprocess.check_output([pionc, "diag", "native-size", "-h", "--json"])
hd = json.loads(h_out.decode("utf-8"))
assert hd["ok"] is True and "usage" in hd, hd
PYEOF

NS_TXT="$("$PIONC" diag native-size "$APP_BIN" --top 5)"
printf '%s' "$NS_TXT" | grep -q 'ext_math' && printf '%s' "$NS_TXT" | grep -q 'packages (by .text bytes):' && printf '%s' "$NS_TXT" | grep -q 'init_consts_body: ' || {
  echo "FAIL: pionc diag native-size text output unexpected: $NS_TXT" >&2
  exit 1
}
NS_BAD="$("$PIONC" diag native-size --top bad "$APP_BIN" --json 2>&1 || true)"
if "$PIONC" diag native-size --top bad "$APP_BIN" --json >/dev/null 2>&1 || ! printf '%s' "$NS_BAD" | grep -q '"ok":false'; then
  echo "FAIL: pionc diag native-size --top bad --json should return JSON error: $NS_BAD" >&2
  exit 1
fi

RUN_P_OUT="$(cd "$WS" && "$PIONC" run -p app)"
if [ "$RUN_P_OUT" != "score=31 raw=21" ]; then
  echo "FAIL: pionc run -p app output mismatch: '$RUN_P_OUT'" >&2
  exit 1
fi

# Virtual root with unique main member auto-selects `app`.
RUN_AUTO_OUT="$(cd "$WS" && "$PIONC" run)"
if [ "$RUN_AUTO_OUT" != "score=31 raw=21" ]; then
  echo "FAIL: pionc run (auto-select unique main) output mismatch: '$RUN_AUTO_OUT'" >&2
  exit 1
fi

# 4. Inside sub-package `cmd/app` with NO path argument: auto-discovers enclosing workspace.
SUB_CHECK="$(cd "$WS/cmd/app" && "$PIONC" check --json)"
printf '%s' "$SUB_CHECK" | grep -q '"ok":true' || {
  echo "FAIL: sub-package pionc check failed: $SUB_CHECK" >&2
  exit 1
}
SUB_RUN="$(cd "$WS/cmd/app" && "$PIONC" run)"
if [ "$SUB_RUN" != "score=31 raw=21" ]; then
  echo "FAIL: sub-package pionc run output mismatch: '$SUB_RUN'" >&2
  exit 1
fi
if [ -f "$WS/cmd/app/pion.lock" ]; then
  echo "FAIL: sub-package should share root pion.lock, not create cmd/app/pion.lock" >&2
  exit 1
fi
grep -q 'name = "ext_aux"' "$WS/pion.lock" || {
  echo "FAIL: sub-package check/run pruned sibling ext_aux from root pion.lock" >&2
  cat "$WS/pion.lock" >&2
  exit 1
}

# 5. Negative check: undeclared { workspace = true } dependency fails cleanly.
mkdir -p "$WS/cmd/bad/src"
wf > "$WS/cmd/bad/pion.toml" <<'EOF'
[package]
name = "bad"
version = "0.1.0"

[dependencies]
ghost = { workspace = true }
EOF
wf > "$WS/cmd/bad/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  let _ = world
  0
}
EOF
set +e
BAD_ERR="$(cd "$WS/cmd/bad" && "$PIONC" check 2>&1)"
BAD_RC=$?
set -e
if [ "$BAD_RC" -eq 0 ]; then
  echo "FAIL: expected undeclared workspace dep to fail, got rc=0" >&2
  exit 1
fi
printf '%s' "$BAD_ERR" | grep -q "not found in \[workspace.dependencies\]" || {
  echo "FAIL: unexpected error for undeclared workspace dep: $BAD_ERR" >&2
  exit 1
}

}

r3_native_size_cases() {
# R3/R4 regressions:
# (1) 48 runtime consts -> init_chunk_* counted in init_consts_body & <root>;
# (2) root-package user trait impl classified into <root>, not <runtime>;
# (3) literal root package `app__deadbeef` preserved verbatim;
# (4) relocated dep with generics + cross-pkg trait impl + fn-value wrapper has 0 spurious diff;
# (5) virtual workspace member moved from cmd/app -> srcapp/app has 0 package/symbol diff;
# (6) adding/removing a second same-named `math` dep never causes spurious diff on unchanged `math__...`;
# (7) renaming user type `Shape__deadbeef` -> `Shape__cafebabe` in generic arg IS reported in symbol diff!
R3_DIR="$TMP_DIR/ns_r3"
mkdir -p "$R3_DIR"
python3 -S - "$R3_DIR/chunks.pion" <<'PYEOF'
import sys
lines = ['fn mk(n : Int) -> String { "v_" + n.to_string() }']
for i in range(48):
    lines.append(f'let G_{i} : String = mk({i})')
lines.append('trait Describe { fn desc(self : Self) -> String }')
lines.append('struct Box1 { x : Int }')
lines.append('impl Describe for Box1 { fn desc(self : Box1) -> String { "b:" + self.x.to_string() } }')
lines.append('pub fn main(world : World) -> Int { let b = Box1::{ x: 7 }; io_println(world, G_0 + G_47 + b.desc()); 0 }')
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
PYEOF
"$PIONC" build -o "$R3_DIR/chunks_bin" "$R3_DIR/chunks.pion"
NS_CHUNKS="$("$PIONC" diag native-size "$R3_DIR/chunks_bin" --top 250 --json)"
python3 -S -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
assert d["symbol_bounds"] in ("exact", "func_starts", "next_symbol"), d
assert d["init_consts_body_fns"] >= 4 and d["init_consts_body_bytes"] >= 400, d
chunks = [s for s in d["top_init_consts_bodies"] if "init_chunk_" in s["name"]]
assert len(chunks) >= 3 and all(s["pkg"] == "<root>" for s in chunks), chunks
impls = [s for s in d["top_symbols"] if "impl_Describe_Box1" in s["name"]]
assert len(impls) >= 1 and all(s["pkg"] == "<root>" for s in impls), impls
' "$NS_CHUNKS"
"$PIONC" diag native-size "$R3_DIR/chunks_bin" --top 5 | grep -q 'top init_consts bodies:' || { echo "FAIL: text output lacks the init_consts bodies section" >&2; exit 1; }

# (3)+(4)+(7): Relocated dep + literal root `app__deadbeef` + type rename Shape__deadbeef -> Shape__cafebabe
mkdir -p "$R3_DIR/w1/sub_a/shapes/src" "$R3_DIR/w1/app/src" "$R3_DIR/w2/sub_b/shapes/src" "$R3_DIR/w2/app/src" "$R3_DIR/w3/sub_b/shapes/src" "$R3_DIR/w3/app/src"
for IDX in 1 2 3; do
  WROOT="$R3_DIR/w$IDX"
  SUB="sub_b"
  if [ "$IDX" = "1" ]; then SUB="sub_a"; fi
  TNAME="Shape__deadbeef"
  if [ "$IDX" = "3" ]; then TNAME="Shape__cafebabe"; fi
  wf > "$WROOT/$SUB/shapes/pion.toml" <<'EOF'
[package]
name = "shapes"
version = "0.1.0"
EOF
  wf > "$WROOT/$SUB/shapes/src/lib.pion" <<EOF
pub trait Area { fn area(self : Self) -> Int }
pub struct $TNAME { pub w : Int }
impl Area for $TNAME { fn area(self : $TNAME) -> Int { self.w * 2 } }
pub fn total[T : Area](xs : Array[T]) -> Int {
  let mut s = 0
  for x in xs { s = s + x.area() }
  s
}
pub fn add1(x : Int) -> Int { x + 1 }
EOF
  wf > "$WROOT/app/pion.toml" <<EOF
[package]
name = "app__deadbeef"
version = "0.1.0"

[dependencies]
shapes = { path = "../$SUB/shapes" }
EOF
  wf > "$WROOT/app/src/main.pion" <<EOF
import "shapes"
struct Sq { s : Int }
impl shapes::Area for Sq { fn area(self : Sq) -> Int { self.s * self.s } }
fn apply(f : (Int) -> Int, x : Int) -> Int { f(x) }
pub fn main(world : World) -> Int {
  let a = shapes::total([shapes::$TNAME::{ w: 3 }])
  let b = shapes::total([Sq::{ s: 4 }])
  let c = apply(shapes::add1, a + b)
  io_println(world, c.to_string())
  0
}
EOF
done
(cd "$R3_DIR/w1/app" && "$PIONC" build -o "$R3_DIR/reloc1")
(cd "$R3_DIR/w2/app" && "$PIONC" build -o "$R3_DIR/reloc2")
(cd "$R3_DIR/w3/app" && "$PIONC" build -o "$R3_DIR/reloc3")
NS_RELOC="$("$PIONC" diag native-size "$R3_DIR/reloc2" --diff "$R3_DIR/reloc1" --top 20 --json)"
python3 -S -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
pkgs = {p["pkg"]: p for p in d["packages"]}
assert "app__deadbeef" in pkgs, pkgs
assert d["diff"]["packages"] == [], d["diff"]
assert d["diff"]["top_symbol_changes"] == [], d["diff"]
' "$NS_RELOC"
NS_TREN="$("$PIONC" diag native-size "$R3_DIR/reloc3" --diff "$R3_DIR/reloc2" --top 20 --json)"
python3 -S -c '
import json, sys
d = json.loads(sys.argv[1])
names = [s["name"] for s in d["diff"]["top_symbol_changes"]]
assert any("Shape__deadbeef" in n for n in names) and any("Shape__cafebabe" in n for n in names), names
' "$NS_TREN"

# (5): Virtual workspace moving entry member `cmd/app` -> `srcapp/app` has 0 package/symbol diff
mkdir -p "$R3_DIR/vw1/cmd/app/src" "$R3_DIR/vw2/srcapp/app/src"
wf > "$R3_DIR/vw1/pion.toml" <<'EOF'
[workspace]
members = ["cmd/app"]
EOF
wf > "$R3_DIR/vw2/pion.toml" <<'EOF'
[workspace]
members = ["srcapp/app"]
EOF
for D in "$R3_DIR/vw1/cmd/app" "$R3_DIR/vw2/srcapp/app"; do
  wf > "$D/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
EOF
  wf > "$D/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int { io_println(world, "ok"); 0 }
EOF
done
(cd "$R3_DIR/vw1" && "$PIONC" build -p app -o "$R3_DIR/vw_bin1")
(cd "$R3_DIR/vw2" && "$PIONC" build -p app -o "$R3_DIR/vw_bin2")
NS_VW="$("$PIONC" diag native-size "$R3_DIR/vw_bin2" --diff "$R3_DIR/vw_bin1" --top 20 --json)"
python3 -S -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["diff"]["packages"] == [] and d["diff"]["top_symbol_changes"] == [], d["diff"]
' "$NS_VW"

# (6): Adding/removing a second same-named `math` dep preserves unchanged `math__...` with 0 diff
mkdir -p "$R3_DIR/mm/m1/src" "$R3_DIR/mm/m2/src" "$R3_DIR/mm/app1/src" "$R3_DIR/mm/app2/src"
wf > "$R3_DIR/mm/m1/pion.toml" <<'EOF'
[package]
name = "math"
version = "0.1.0"
EOF
wf > "$R3_DIR/mm/m1/src/lib.pion" <<'EOF'
pub fn score(x : Int) -> Int { x * 7 + 1 }
EOF
wf > "$R3_DIR/mm/m2/pion.toml" <<'EOF'
[package]
name = "math"
version = "0.2.0"
EOF
wf > "$R3_DIR/mm/m2/src/lib.pion" <<'EOF'
pub fn bonus(x : Int) -> Int { x * 11 + 3 }
EOF
wf > "$R3_DIR/mm/app1/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
[dependencies]
math = { path = "../m1" }
EOF
wf > "$R3_DIR/mm/app1/src/main.pion" <<'EOF'
import "math"
pub fn main(world : World) -> Int { io_println(world, math::score(5).to_string()); 0 }
EOF
wf > "$R3_DIR/mm/app2/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
[dependencies]
math = { path = "../m1" }
math2 = { package = "math", path = "../m2" }
EOF
wf > "$R3_DIR/mm/app2/src/main.pion" <<'EOF'
import "math"
import "math2"
pub fn main(world : World) -> Int { io_println(world, (math::score(5) + math2::bonus(2)).to_string()); 0 }
EOF
(cd "$R3_DIR/mm/app1" && "$PIONC" build -o "$R3_DIR/mm_bin1")
(cd "$R3_DIR/mm/app2" && "$PIONC" build -o "$R3_DIR/mm_bin2")
NS_MM1="$("$PIONC" diag native-size "$R3_DIR/mm_bin1" --json)"
NS_MM_ADD="$("$PIONC" diag native-size "$R3_DIR/mm_bin2" --diff "$R3_DIR/mm_bin1" --top 20 --json)"
NS_MM_DEL="$("$PIONC" diag native-size "$R3_DIR/mm_bin1" --diff "$R3_DIR/mm_bin2" --top 20 --json)"
python3 -S -c '
import json, sys
b1 = json.loads(sys.argv[1])
add_d = json.loads(sys.argv[2])
del_d = json.loads(sys.argv[3])
orig_math = [p["pkg"] for p in b1["packages"] if p.get("base_name") == "math"][0]
for label, dd in (("add", add_d), ("del", del_d)):
    dp = [p["pkg"] for p in dd["diff"]["packages"]]
    ds = [s["name"] for s in dd["diff"]["top_symbol_changes"]]
    assert orig_math not in dp, (label, orig_math, dd["diff"]["packages"])
    assert not any("fn_score" in n for n in ds), (label, ds)
    assert any(p != orig_math and p.startswith("math__") for p in dp), (label, dp)
' "$NS_MM1" "$NS_MM_ADD" "$NS_MM_DEL"

# (7): Root `math` + relocated dep `math` with opposite `score` deltas keep distinct pkg & sym keys
mkdir -p "$R3_DIR/coll/d1/src" "$R3_DIR/coll/d2/src" "$R3_DIR/coll/root1/src" "$R3_DIR/coll/root2/src"
wf > "$R3_DIR/coll/d1/pion.toml" <<'EOF'
[package]
name = "math"
version = "0.1.0"
EOF
wf > "$R3_DIR/coll/d1/src/lib.pion" <<'EOF'
pub fn score(x : Int) -> Int {
  let a = x * 3 + 1
  let b = a * 5 + 2
  let c = b * 7 + 3
  let d = c * 11 + 4
  d - a - b - c + x
}
EOF
wf > "$R3_DIR/coll/d2/pion.toml" <<'EOF'
[package]
name = "math"
version = "0.1.0"
EOF
wf > "$R3_DIR/coll/d2/src/lib.pion" <<'EOF'
pub fn score(x : Int) -> Int { x + 1 }
EOF
wf > "$R3_DIR/coll/root1/pion.toml" <<'EOF'
[package]
name = "math"
version = "0.1.0"
[dependencies]
dep = { package = "math", path = "../d1" }
EOF
wf > "$R3_DIR/coll/root1/src/main.pion" <<'EOF'
import "dep"
fn score(x : Int) -> Int { x + 2 }
pub fn main(world : World) -> Int { io_println(world, (score(3) + dep::score(4)).to_string()); 0 }
EOF
wf > "$R3_DIR/coll/root2/pion.toml" <<'EOF'
[package]
name = "math"
version = "0.1.0"
[dependencies]
dep = { package = "math", path = "../d2" }
EOF
wf > "$R3_DIR/coll/root2/src/main.pion" <<'EOF'
import "dep"
fn score(x : Int) -> Int {
  let a = x * 13 + 7
  let b = a * 17 + 9
  let c = b * 19 + 11
  let d = c * 23 + 13
  a + b + c + d
}
pub fn main(world : World) -> Int { io_println(world, (score(3) + dep::score(4)).to_string()); 0 }
EOF
(cd "$R3_DIR/coll/root1" && "$PIONC" build -o "$R3_DIR/coll_bin1")
(cd "$R3_DIR/coll/root2" && "$PIONC" build -o "$R3_DIR/coll_bin2")
NS_COLL="$("$PIONC" diag native-size "$R3_DIR/coll_bin2" --diff "$R3_DIR/coll_bin1" --top 50 --json)"
python3 -S -c '
import json, sys
d = json.loads(sys.argv[1])
dp = d["diff"]["packages"]
pkg_keys = [p["pkg"] for p in dp]
assert len(pkg_keys) == len(set(pkg_keys)), dp
assert "math" in pkg_keys and any(k.startswith("math__") for k in pkg_keys), dp
scores = [s for s in d["diff"]["top_symbol_changes"] if "fn_score" in s["name"]]
assert any(s["pkg"] == "math" and s["delta_bytes"] > 0 for s in scores), scores
assert any(s["pkg"].startswith("math__") and s["delta_bytes"] < 0 for s in scores), scores
' "$NS_COLL"

# (8): Local trait impl for relocated foreign type `models::Boxed` has 0 diff; type rename keeps 2 syms
mkdir -p "$R3_DIR/tr/m1/src" "$R3_DIR/tr/m2/src" "$R3_DIR/tr/m3/src" "$R3_DIR/tr/r1/src" "$R3_DIR/tr/r2/src" "$R3_DIR/tr/r3/src"
for M in m1 m2; do
  wf > "$R3_DIR/tr/$M/pion.toml" <<'EOF'
[package]
name = "models"
version = "0.1.0"
EOF
  wf > "$R3_DIR/tr/$M/src/lib.pion" <<'EOF'
pub struct Boxed { pub w : Int, pub h : Int }
EOF
done
wf > "$R3_DIR/tr/m3/pion.toml" <<'EOF'
[package]
name = "models"
version = "0.1.0"
EOF
wf > "$R3_DIR/tr/m3/src/lib.pion" <<'EOF'
pub struct Box__cafebabe { pub w : Int, pub h : Int }
EOF
for PAIR in "r1:m1:Boxed" "r2:m2:Boxed" "r3:m3:Box__cafebabe"; do
  R="${PAIR%%:*}"
  REST="${PAIR#*:}"
  M="${REST%%:*}"
  TY="${REST#*:}"
  wf > "$R3_DIR/tr/$R/pion.toml" <<EOF
[package]
name = "runner"
version = "0.1.0"
[dependencies]
models = { path = "../$M" }
EOF
  wf > "$R3_DIR/tr/$R/src/main.pion" <<EOF
import "models"
trait Area { fn area(self) -> Int }
impl Area for models::$TY { fn area(self) -> Int { self.w * self.h } }
fn measure[T : Area](x : T) -> Int { x.area() }
pub fn main(world : World) -> Int {
  let b = models::$TY::{ w: 4, h: 6 }
  io_println(world, measure(b).to_string())
  0
}
EOF
done
(cd "$R3_DIR/tr/r1" && "$PIONC" build -o "$R3_DIR/tr_bin1")
(cd "$R3_DIR/tr/r2" && "$PIONC" build -o "$R3_DIR/tr_bin2")
(cd "$R3_DIR/tr/r3" && "$PIONC" build -o "$R3_DIR/tr_bin3")
NS_TR_MOVE="$("$PIONC" diag native-size "$R3_DIR/tr_bin2" --diff "$R3_DIR/tr_bin1" --top 50 --json)"
NS_TR_REN="$("$PIONC" diag native-size "$R3_DIR/tr_bin3" --diff "$R3_DIR/tr_bin2" --top 50 --json)"
python3 -S -c '
import json, sys
mv = json.loads(sys.argv[1])
rn = json.loads(sys.argv[2])
assert mv["diff"]["packages"] == [] and mv["diff"]["top_symbol_changes"] == [], mv["diff"]
rnames = [s["name"] for s in rn["diff"]["top_symbol_changes"]]
assert any("Boxed" in n for n in rnames) and any("Box__cafebabe" in n for n in rnames), rnames
' "$NS_TR_MOVE" "$NS_TR_REN"

# (9): Package diff sum conservation (`sum(pkg_deltas) == new_attr - old_attr`) including 0 <-> non-zero package transition (forward + reverse)
python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
import json, os, struct, subprocess, sys
pionc, tmp = sys.argv[1], sys.argv[2]
def make_elf(syms, text_size=0x300):
    shstr = b"\0.text\0.symtab\0.strtab\0.shstrtab\0"
    strtab = b"\0"; symtab = b"\0" * 24
    for name, off, sz, bind in syms:
        noff = len(strtab); strtab += name.encode("utf-8") + b"\0"
        symtab += struct.pack("<IBBHQQ", noff, (bind << 4) | 2, 0, 1, 0x1000 + off, sz)
    o_text = 0x100; o_sym = o_text + text_size; o_str = o_sym + len(symtab); o_shs = o_str + len(strtab)
    o_sh = (o_shs + len(shstr) + 7) & ~7
    ehdr = struct.pack("<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01" + b"\0"*9, 2, 62, 1, 0x1000, 0, o_sh, 0, 64, 0, 0, 64, 5, 4)
    shdrs = b"".join([
        struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
        struct.pack("<IIQQQQIIQQ", 1, 1, 6, 0x1000, o_text, text_size, 0, 0, 16, 0),
        struct.pack("<IIQQQQIIQQ", 7, 2, 0, 0, o_sym, len(symtab), 3, 1, 8, 24),
        struct.pack("<IIQQQQIIQQ", 15, 3, 0, 0, o_str, len(strtab), 0, 0, 1, 0),
        struct.pack("<IIQQQQIIQQ", 23, 3, 0, 0, o_shs, len(shstr), 0, 0, 1, 0),
    ])
    pad = b"\0" * (o_sh - (o_shs + len(shstr)))
    return ehdr + b"\0" * (o_text - 64) + b"\x90" * text_size + symtab + strtab + shstr + pad + shdrs

p_old = os.path.join(tmp, "zero_pkg_old.elf")
p_new = os.path.join(tmp, "zero_pkg_new.elf")
# Old binary: runner references `models__11223344::Boxed` in a trait impl, while `models__11223344` has 0 .text bytes.
# New binary: `models__11223344` gains a 31 B function while runner grows by 7 B (total +38 B).
with open(p_old, "wb") as f:
    f.write(make_elf([
        ("pion_pkg_runner_impl_0_0P4_Area_N31_models_u_u11223344_x3a_x3aBoxed_M4_area", 0x0, 20, 1),
    ]))
with open(p_new, "wb") as f:
    f.write(make_elf([
        ("pion_pkg_runner_impl_0_0P4_Area_N31_models_u_u11223344_x3a_x3aBoxed_M4_area", 0x0, 27, 1),
        ("pion_pkg_0L18_models_u_u11223344_fn_helper", 0x40, 31, 1),
    ]))
r_old = json.loads(subprocess.check_output([pionc, "diag", "native-size", p_old, "--json"]))
r_new = json.loads(subprocess.check_output([pionc, "diag", "native-size", p_new, "--json"]))
fwd = json.loads(subprocess.check_output([pionc, "diag", "native-size", p_new, "--diff", p_old, "--top", "20", "--json"]))
rev = json.loads(subprocess.check_output([pionc, "diag", "native-size", p_old, "--diff", p_new, "--top", "20", "--json"]))
assert sum(p["delta_bytes"] for p in fwd["diff"]["packages"]) == r_new["attributed_code_bytes"] - r_old["attributed_code_bytes"], fwd["diff"]
assert sum(p["delta_bytes"] for p in rev["diff"]["packages"]) == r_old["attributed_code_bytes"] - r_new["attributed_code_bytes"], rev["diff"]
fwd_pkgs = {p["pkg"]: p["delta_bytes"] for p in fwd["diff"]["packages"]}
rev_pkgs = {p["pkg"]: p["delta_bytes"] for p in rev["diff"]["packages"]}
assert fwd_pkgs.get("models__11223344") == 31 and fwd_pkgs.get("runner") == 7, fwd_pkgs
assert rev_pkgs.get("models__11223344") == -31 and rev_pkgs.get("runner") == -7, rev_pkgs
PYEOF
}

parallel_checks() {
# 6. Parallel `pionc check` DAG determinism, `-p`/`--exclude`, multi-dir coalescing,
#    strict CLI slot order, `--fix --jobs 4`, and CLI flag validation.
PWS="$TMP_DIR/par_check_ws"
mkdir -p "$PWS/base/src" "$PWS/mid1/src" "$PWS/mid2/src" "$PWS/mid3/src" "$PWS/app1/src" "$PWS/app2/src"
wf > "$PWS/pion.toml" <<'EOF'
[workspace]
members = ["base", "mid1", "mid2", "mid3", "app1", "app2"]
EOF
wf > "$PWS/base/pion.toml" <<'EOF'
[package]
name = "base"
version = "0.1.0"
EOF
wf > "$PWS/base/src/lib.pion" <<'EOF'
pub fn base_val(x : Int) -> Int {
  x + 1
}
EOF
for m in mid1 mid2 mid3; do
  wf > "$PWS/$m/pion.toml" <<EOF
[package]
name = "$m"
version = "0.1.0"
[dependencies]
base = { path = "../base" }
EOF
  wf > "$PWS/$m/src/lib.pion" <<EOF
import "base"
pub fn ${m}_val(x : Int) -> Int {
  base::base_val(x) + 10
}
EOF
done
wf > "$PWS/app1/pion.toml" <<'EOF'
[package]
name = "app1"
version = "0.1.0"
[dependencies]
mid1 = { path = "../mid1" }
mid2 = { path = "../mid2" }
EOF
wf > "$PWS/app1/src/lib.pion" <<'EOF'
import "mid1"
import "mid2"
pub fn app1_val(x : Int) -> Int {
  mid1::mid1_val(x) + mid2::mid2_val(x)
}
EOF
wf > "$PWS/app2/pion.toml" <<'EOF'
[package]
name = "app2"
version = "0.1.0"
[dependencies]
mid3 = { path = "../mid3" }
EOF
wf > "$PWS/app2/src/lib.pion" <<'EOF'
import "mid3"
pub fn app2_val(x : Int) -> Int {
  mid3::mid3_val(x) + 1
}
EOF

# 6a. Clean cold --jobs 1 vs --jobs 4 vs warm --jobs 4 byte-identical.
C_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_cas_j1" "$PIONC" check --jobs 1 --json "$PWS")"
C_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_cas_j4" "$PIONC" check --jobs 4 --json "$PWS")"
C_WARM="$(PION_CACHE_DIR="$TMP_DIR/pc_cas_j4" "$PIONC" check --jobs 4 --json "$PWS")"
if [ "$C_J1" != '{"ok":true,"diagnostics":[]}' ] || [ "$C_J4" != "$C_J1" ] || [ "$C_WARM" != "$C_J1" ]; then
  echo "FAIL: clean parallel check mismatch: j1=$C_J1 j4=$C_J4 warm=$C_WARM" >&2
  exit 1
fi

# 6b. Upstream + sibling + cascading errors: --jobs 1 == --jobs 4 byte-for-byte.
wf > "$PWS/base/src/lib.pion" <<'EOF'
pub fn base_val(x : Int) -> Int {
  let _ = x
  "broken_base"
}
EOF
wf > "$PWS/mid2/src/lib.pion" <<'EOF'
import "base"
pub fn mid2_val(x : Int) -> Int {
  let _ = base::base_val(x)
  "broken_mid2"
}
EOF
wf > "$PWS/app1/src/lib.pion" <<'EOF'
import "mid1"
import "mid2"
pub fn app1_val(x : Int) -> Int {
  let _ = mid1::mid1_val(x) + mid2::mid2_val(x)
  "broken_app1"
}
EOF
set +e
ERR_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_err_j1" "$PIONC" check --jobs 1 --json "$PWS")"
RC_J1=$?
ERR_J4A="$(PION_CACHE_DIR="$TMP_DIR/pc_err_j4a" "$PIONC" check --jobs 4 --json "$PWS")"
RC_J4A=$?
ERR_J4B="$(PION_CACHE_DIR="$TMP_DIR/pc_err_j4b" "$PIONC" check --jobs 4 --json "$PWS")"
RC_J4B=$?
set -e
if [ "$RC_J1" -eq 0 ] || [ "$RC_J4A" -eq 0 ] || [ "$ERR_J1" != "$ERR_J4A" ] || [ "$ERR_J1" != "$ERR_J4B" ]; then
  echo "FAIL: cascading error check --jobs 1 vs --jobs 4 diverged:" >&2
  echo "  j1 ($RC_J1):  $ERR_J1" >&2
  echo "  j4a ($RC_J4A): $ERR_J4A" >&2
  echo "  j4b ($RC_J4B): $ERR_J4B" >&2
  exit 1
fi

# 6c. Partial failure isolation (fix base; keep mid2 & app1 broken):
#     clean pkgs hit CAS on 2nd run, broken pkgs miss; -p / --exclude skip broken pkgs.
wf > "$PWS/base/src/lib.pion" <<'EOF'
pub fn base_val(x : Int) -> Int {
  x + 1
}
EOF
set +e
PART_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_part_j1" "$PIONC" check --jobs 1 --json "$PWS")"
PART_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_part_j4" "$PIONC" check --jobs 4 --json "$PWS")"
PART_TRACE="$(PION_CACHE_DIR="$TMP_DIR/pc_part_j4" PION_TRACE_CAS=1 "$PIONC" check --jobs 4 --json "$PWS" 2>&1 >/dev/null)"
set -e
if [ "$PART_J1" != "$PART_J4" ]; then
  echo "FAIL: partial failure --jobs 1 vs --jobs 4 mismatch" >&2
  exit 1
fi
printf '%s' "$PART_TRACE" | grep -q '\[cas-check\] pkg=base HIT' || { echo "FAIL: base did not HIT CAS: $PART_TRACE" >&2; exit 1; }
printf '%s' "$PART_TRACE" | grep -q '\[cas-check\] pkg=mid1 HIT' || { echo "FAIL: mid1 did not HIT CAS: $PART_TRACE" >&2; exit 1; }
printf '%s' "$PART_TRACE" | grep -q '\[cas-check\] pkg=app2 HIT' || { echo "FAIL: app2 did not HIT CAS: $PART_TRACE" >&2; exit 1; }
printf '%s' "$PART_TRACE" | grep -q '\[cas-check\] pkg=mid2 MISS' || { echo "FAIL: broken mid2 should MISS CAS: $PART_TRACE" >&2; exit 1; }

# Repeatable -p and --exclude select only healthy packages.
FLT_P="$(PION_CACHE_DIR="$TMP_DIR/pc_part_j4" "$PIONC" check -p mid1 -p app2 --json "$PWS")"
FLT_EX="$(PION_CACHE_DIR="$TMP_DIR/pc_part_j4" "$PIONC" check --exclude mid2 --exclude app1 --json "$PWS")"
if [ "$FLT_P" != '{"ok":true,"diagnostics":[]}' ] || [ "$FLT_EX" != '{"ok":true,"diagnostics":[]}' ]; then
  echo "FAIL: -p/--exclude check filtering failed: p=$FLT_P ex=$FLT_EX" >&2
  exit 1
fi

# Unknown -p / --exclude must fail.
set +e
UNK_P="$("$PIONC" check -p does_not_exist --json "$PWS" 2>&1)"
UNK_P_RC=$?
UNK_EX="$("$PIONC" check --exclude does_not_exist --json "$PWS" 2>&1)"
UNK_EX_RC=$?
set -e
if [ "$UNK_P_RC" -eq 0 ] || [ "$UNK_EX_RC" -eq 0 ]; then
  echo "FAIL: unknown -p/--exclude should fail (rc=$UNK_P_RC,$UNK_EX_RC)" >&2
  exit 1
fi
printf '%s' "$UNK_P" | grep -q 'no package `does_not_exist`' || { echo "FAIL: bad unknown -p error: $UNK_P" >&2; exit 1; }
printf '%s' "$UNK_EX" | grep -q 'no package `does_not_exist`' || { echo "FAIL: bad unknown --exclude error: $UNK_EX" >&2; exit 1; }

# 6d. Multi-dir coalescing (ignores broken sibling mid2) + interleaved CLI slot order + dedup.
COALESCE_OK="$(PION_CACHE_DIR="$TMP_DIR/pc_part_j4" "$PIONC" check --jobs 4 --json "$PWS/mid1" "$PWS/app2")"
if [ "$COALESCE_OK" != '{"ok":true,"diagnostics":[]}' ]; then
  echo "FAIL: coalesced healthy dirs failed: $COALESCE_OK" >&2
  exit 1
fi

PWS2="$TMP_DIR/par_check_ws2"
mkdir -p "$PWS2/src"
wf > "$PWS2/pion.toml" <<'EOF'
[package]
name = "ws2_x"
version = "0.1.0"
EOF
wf > "$PWS2/src/lib.pion" <<'EOF'
pub fn ws2_bad() -> Int {
  "broken_ws2"
}
EOF
set +e
INTER_OUT="$(PION_CACHE_DIR="$TMP_DIR/pc_inter" "$PIONC" check --jobs 4 --json "$PWS/mid2" "$PWS2" "$PWS/app1")"
INTER_RC=$?
set -e
if [ "$INTER_RC" -eq 0 ]; then
  echo "FAIL: interleaved broken check should fail" >&2
  exit 1
fi
python3 -S - "$INTER_OUT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is False, d
files = [x["file"] for x in d["diagnostics"]]
mid2_idxs = [i for i, f in enumerate(files) if "/mid2/" in f or "\\mid2\\" in f]
ws2_idxs = [i for i, f in enumerate(files) if "par_check_ws2" in f]
app1_idxs = [i for i, f in enumerate(files) if "/app1/" in f or "\\app1\\" in f]
assert len(mid2_idxs) == 1, f"expected deduped mid2 diagnostic once, got {files}"
assert len(ws2_idxs) == 1, f"expected ws2 diagnostic once, got {files}"
assert len(app1_idxs) == 1, f"expected app1 diagnostic once, got {files}"
assert mid2_idxs[0] < ws2_idxs[0] < app1_idxs[0], f"wrong CLI slot order: {files}"
PY

# 6e. Mixed manifest dir + bare .pion file, --package on bare file, invalid --jobs, --fix --jobs 4.
BARE_F="$TMP_DIR/bare_check.pion"
wf > "$BARE_F" <<'EOF'
pub fn ok_bare() -> Int { 1 }
EOF
set +e
MIX_OUT="$("$PIONC" check --json "$PWS/mid1" "$BARE_F" 2>&1)"
MIX_RC=$?
BARE_P_OUT="$("$PIONC" check -p mid1 --json "$BARE_F" 2>&1)"
BARE_P_RC=$?
BAD_J_OUT="$("$PIONC" check --jobs 0 --json "$PWS/mid1" 2>&1)"
BAD_J_RC=$?
SRV_EX_OUT="$("$PIONC" check --server --exclude mid1 "$PWS" 2>&1)"
SRV_EX_RC=$?
set -e
if [ "$MIX_RC" -eq 0 ] || [ "$BARE_P_RC" -eq 0 ] || [ "$BAD_J_RC" -eq 0 ] || [ "$SRV_EX_RC" -eq 0 ]; then
  echo "FAIL: expected negative CLI check guards to fail ($MIX_RC,$BARE_P_RC,$BAD_J_RC,$SRV_EX_RC)" >&2
  exit 1
fi
printf '%s' "$MIX_OUT" | grep -q 'cannot mix pion.toml' || { echo "FAIL: unexpected mix error: $MIX_OUT" >&2; exit 1; }
"$PIONC" test --help | grep -Fq -- '--filter <substr>'
if TEST_MIX=$("$PIONC" test "$BARE_F" "$PWS/mid1/pion.toml" 2>&1); then
  echo "FAIL: test accepted mixed targets" >&2
  exit 1
fi
for want in 'cannot mix pion.toml' "package directories: $PWS/mid1/pion.toml" "bare .pion files: $BARE_F" \
  'pass only package directories (use --filter to select tests), or only bare .pion files'; do
  printf '%s\n' "$TEST_MIX" | grep -Fq -- "$want" || { echo "FAIL: missing $want in $TEST_MIX" >&2; exit 1; }
done
for want in "package directories: $PWS/mid1" "bare .pion files: $BARE_F" \
  'pass only package directories, or only bare .pion files'; do
  printf '%s\n' "$MIX_OUT" | grep -Fq -- "$want" || { echo "FAIL: missing $want in $MIX_OUT" >&2; exit 1; }
done
if MANY=$("$PIONC" check "$PWS/mid1" "$PWS/mid1" "$PWS/mid1" "$PWS/mid1" "$PWS/mid1" \
  a.pion b.pion c.pion d.pion e.pion f.pion 2>&1); then
  echo "FAIL: check accepted mixed targets" >&2
  exit 1
fi
printf '%s\n' "$MANY" | grep -Fq '... (+1 more); bare .pion files: a.pion, b.pion, c.pion, d.pion ... (+2 more)' || {
  echo "FAIL: unexpected mixed target truncation: $MANY" >&2
  exit 1
}
printf '%s' "$BARE_P_OUT" | grep -q -- '--package needs a pion.toml' || { echo "FAIL: unexpected bare -p error: $BARE_P_OUT" >&2; exit 1; }
printf '%s' "$BAD_J_OUT" | grep -q -- '--jobs requires a positive integer' || { echo "FAIL: unexpected --jobs 0 error: $BAD_J_OUT" >&2; exit 1; }

wf > "$PWS2/src/lib.pion" <<'EOF'
pub fn ws2_bad() {
  "broken_ws2"
}
EOF
FIX_OUT="$(PION_CACHE_DIR="$TMP_DIR/pc_fix" "$PIONC" check --fix --jobs 4 --json "$PWS2")"
printf '%s' "$FIX_OUT" | grep -q '"ok":true' || { echo "FAIL: check --fix --jobs 4 failed: $FIX_OUT" >&2; exit 1; }
printf '%s' "$FIX_OUT" | grep -q '"fixed":1' || { echo "FAIL: check --fix --jobs 4 expected fixed=1: $FIX_OUT" >&2; exit 1; }

# 6f. Cross-package E_PRIVATE_SYMBOL edits across --jobs 1 vs --jobs 4 on both cold
# and warm caches; --fix leaves what is private private.
mk_priv_ws() {
  local dst="$1"
  mkdir -p "$dst/base/src" "$dst/c1/src" "$dst/c2/src"
  wf > "$dst/pion.toml" <<'EOF'
[workspace]
members = ["base", "c1", "c2"]
EOF
  wf > "$dst/base/pion.toml" <<'EOF'
[package]
name = "pbase"
version = "0.1.0"
EOF
  wf > "$dst/base/src/lib.pion" <<'EOF'
fn hidden() -> Int { 42 }
pub fn visible() -> Int { hidden() }
EOF
  wf > "$dst/c1/pion.toml" <<'EOF'
[package]
name = "pc1"
version = "0.1.0"

[dependencies]
pbase = { path = "../base" }
EOF
  wf > "$dst/c1/src/lib.pion" <<'EOF'
import "pbase"
pub fn use1() -> Int { pbase::hidden() }
EOF
  wf > "$dst/c2/pion.toml" <<'EOF'
[package]
name = "pc2"
version = "0.1.0"

[dependencies]
pbase = { path = "../base" }
EOF
  wf > "$dst/c2/src/lib.pion" <<'EOF'
import "pbase"
pub fn use2() -> Int { pbase::hidden() }
EOF
}

PRIV_WS="$TMP_DIR/priv_fix_ws"
mk_priv_ws "$PRIV_WS"
set +e
PRIV_COLD_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_priv_cold_j1" "$PIONC" check --jobs 1 --json "$PRIV_WS")"
PRIV_COLD_J1_RC=$?
PRIV_COLD_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_priv_cold_j4" "$PIONC" check --jobs 4 --json "$PRIV_WS")"
PRIV_COLD_J4_RC=$?
# Warm cache: pbase is already cached in pc_priv_cold_j1 / pc_priv_cold_j4!
PRIV_WARM_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_priv_cold_j1" "$PIONC" check --jobs 1 --json "$PRIV_WS")"
PRIV_WARM_J1_RC=$?
PRIV_WARM_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_priv_cold_j4" "$PIONC" check --jobs 4 --json "$PRIV_WS")"
PRIV_WARM_J4_RC=$?
set -e
if [ "$PRIV_COLD_J1_RC" -eq 0 ] || [ "$PRIV_COLD_J4_RC" -eq 0 ] || [ "$PRIV_WARM_J1_RC" -eq 0 ] || [ "$PRIV_WARM_J4_RC" -eq 0 ]; then
  echo "FAIL: cross-pkg private symbol check should fail" >&2
  exit 1
fi
if [ "$PRIV_COLD_J1" != "$PRIV_COLD_J4" ] || [ "$PRIV_COLD_J1" != "$PRIV_WARM_J1" ] || [ "$PRIV_COLD_J1" != "$PRIV_WARM_J4" ]; then
  echo "FAIL: cross-pkg E_PRIVATE_SYMBOL JSON diverged across jobs/cache" >&2
  echo "cold j1: $PRIV_COLD_J1" >&2
  echo "cold j4: $PRIV_COLD_J4" >&2
  echo "warm j1: $PRIV_WARM_J1" >&2
  echo "warm j4: $PRIV_WARM_J4" >&2
  exit 1
fi
python3 -S - "$PRIV_COLD_J4" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is False, d
diags = d["diagnostics"]
assert len(diags) == 2, diags
for diag in diags:
    assert diag["code"] == "E_PRIVATE_SYMBOL", diag
    edits = diag.get("edits", [])
    assert len(edits) == 1, f"missing cross-pkg edit: {diag}"
    assert edits[0]["replacement"] == "pub " and edits[0]["applicability"] == "maybe", edits
    assert edits[0]["file"].endswith("lib.pion") and not edits[0]["file"].endswith(".pionstub"), edits
PY

for jobs in 1 4; do
  if PRIV_FIX_OUT="$(PION_CACHE_DIR="$TMP_DIR/pc_priv_cold_j1" "$PIONC" check --fix --jobs "$jobs" --json "$PRIV_WS")"; then
    echo "FAIL: priv --fix --jobs $jobs made a private function public: $PRIV_FIX_OUT" >&2
    exit 1
  fi
  printf '%s' "$PRIV_FIX_OUT" | grep -q '"fixed":0' || { echo "FAIL: priv --fix --jobs $jobs expected fixed=0: $PRIV_FIX_OUT" >&2; exit 1; }
done
grep -q '^fn hidden' "$PRIV_WS/base/src/lib.pion" || { echo "FAIL: priv --fix wrote to $PRIV_WS/base" >&2; exit 1; }

# 6f2. `check --fix` leaves a git dependency's checkout in the shared cache as its
# commit has it: `pub ` written there would hold on this machine alone.
GFIX="$TMP_DIR/git_fix"
mkdir -p "$GFIX/dep/src" "$GFIX/app/src"
printf '[package]\nname = "gdep"\nversion = "0.1.0"\n' > "$GFIX/dep/pion.toml"
printf 'fn hidden() -> Int { 42 }\npub fn visible() -> Int { hidden() }\n' > "$GFIX/dep/src/lib.pion"
git -C "$GFIX/dep" init -q
git -C "$GFIX/dep" add -A
git -C "$GFIX/dep" -c user.name=test -c user.email=test@example.com commit -qm one
printf '[package]\nname = "gapp"\nversion = "0.1.0"\n\n[dependencies]\ngdep = { git = "file://%s/dep", rev = "%s" }\n' \
  "$GFIX" "$(git -C "$GFIX/dep" rev-parse HEAD)" > "$GFIX/app/pion.toml"
printf 'import "gdep"\npub fn f() -> Int { gdep::hidden() }\n' > "$GFIX/app/src/lib.pion"
if GFIX_OUT="$(PION_GIT_CACHE_DIR="$GFIX/cache" PION_CACHE_DIR="$TMP_DIR/pc_git_fix" "$PIONC" check --fix --json "$GFIX/app")"; then
  echo "FAIL: check --fix made a git dependency's private function public: $GFIX_OUT" >&2
  exit 1
fi
printf '%s' "$GFIX_OUT" | grep -q '"code":"E_PRIVATE_SYMBOL"' || { echo "FAIL: git dep --fix lost its error: $GFIX_OUT" >&2; exit 1; }
if grep -rq '^pub fn hidden' "$GFIX/cache"; then
  echo "FAIL: check --fix wrote to the shared git cache" >&2
  exit 1
fi

# 6f3. A library gives something a new name (`#![renamed(...)]`): an app that
# checked clean against the old one is told the new name, and `--fix` writes it.
RFIX="$TMP_DIR/renamed"
mkdir -p "$RFIX/kit/src" "$RFIX/app/src"
printf '[package]\nname = "kit"\nversion = "0.1.0"\n' > "$RFIX/kit/pion.toml"
printf 'pub fn badge(variant~ : Int) -> Int { variant }\n' > "$RFIX/kit/src/lib.pion"
printf '[package]\nname = "rapp"\nversion = "0.1.0"\n\n[dependencies]\nkit = { path = "../kit" }\n' > "$RFIX/app/pion.toml"
printf 'import "kit" as ui\npub fn f() -> Int { ui::badge(variant=2) }\n' > "$RFIX/app/src/lib.pion"
PION_CACHE_DIR="$TMP_DIR/pc_renamed" "$PIONC" check "$RFIX/app" >/dev/null || { echo "FAIL: renamed: the app before" >&2; exit 1; }
printf '#![renamed("badge", "tag")]\n#![renamed("tag(variant)", "kind")]\npub fn tag(kind~ : Int) -> Int { kind }\n' > "$RFIX/kit/src/lib.pion"
RFIX_OUT="$(PION_CACHE_DIR="$TMP_DIR/pc_renamed" "$PIONC" check --json "$RFIX/app" || true)"
printf '%s' "$RFIX_OUT" | grep -q '`badge` is called `tag` now' || { echo "FAIL: renamed: the new name is not said: $RFIX_OUT" >&2; exit 1; }
RFIX_OUT="$(PION_CACHE_DIR="$TMP_DIR/pc_renamed" "$PIONC" check --fix --json "$RFIX/app")" || { echo "FAIL: renamed: --fix: $RFIX_OUT" >&2; exit 1; }
grep -q '^pub fn f() -> Int { ui::tag(kind=2) }' "$RFIX/app/src/lib.pion" || { echo "FAIL: renamed: --fix wrote $(cat "$RFIX/app/src/lib.pion")" >&2; exit 1; }

# 6f4. What is wrong in a default value is listed once, at the default and in the names of
# its package, though every package that leaves the argument out finds it again.
DFL_WS="$TMP_DIR/default_ws"
mkdir -p "$DFL_WS/base/src" "$DFL_WS/m1/src" "$DFL_WS/m2/src"
printf '[workspace]\nmembers = ["base", "m1", "m2"]\n' > "$DFL_WS/pion.toml"
printf '[package]\nname = "dbase"\nversion = "0.1.0"\n' > "$DFL_WS/base/pion.toml"
printf 'pub enum Kind { Plain }\npub fn show(k~ : Kind = Kind::Nop, n~ : Int = missing) -> Int { ignore(k); n }\n' > "$DFL_WS/base/src/lib.pion"
for m in m1 m2; do
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\ndbase = { path = "../base" }\n' "$m" > "$DFL_WS/$m/pion.toml"
  printf 'import "dbase"\npub fn %s() -> Int { dbase::show() + dbase::show() }\n' "$m" > "$DFL_WS/$m/src/lib.pion"
done
for how in "--jobs 1" "--jobs 4" --fix; do
  # shellcheck disable=SC2086
  DFL_OUT="$(PION_CACHE_DIR="$TMP_DIR/pc_default" "$PIONC" check $how --json "$DFL_WS" || true)"
  [ "$(printf '%s\n' "$DFL_OUT" | grep -o '"message":"[^"]*"' | tr '\n' ' ')" = '"message":"enum `Kind` has no variant `Nop`" "message":"undefined identifier `missing`" ' ] || {
    echo "FAIL: two wrong default values, check $how: $DFL_OUT" >&2
    exit 1
  }
done

# 6g. Filtered transitive dependency CLI slot ordering (`-p base -p ext ws/aa ext ws/bb`
# emits `base` before `ext`; `-p bb -p ext ws/aa ext ws/bb` emits `ext` before `base`).
FLT_WS="$TMP_DIR/flt_slot_ws"
FLT_EXT="$TMP_DIR/flt_slot_ext"
mkdir -p "$FLT_WS/base/src" "$FLT_WS/aa/src" "$FLT_WS/bb/src" "$FLT_EXT/src"
wf > "$FLT_WS/pion.toml" <<'EOF'
[workspace]
members = ["base", "aa", "bb"]
EOF
wf > "$FLT_WS/base/pion.toml" <<'EOF'
[package]
name = "fbase"
version = "0.1.0"
EOF
wf > "$FLT_WS/base/src/lib.pion" <<'EOF'
pub fn fbase_bad() -> Int { "broken_fbase" }
EOF
wf > "$FLT_WS/aa/pion.toml" <<'EOF'
[package]
name = "faa"
version = "0.1.0"

[dependencies]
fbase = { path = "../base" }
EOF
wf > "$FLT_WS/aa/src/lib.pion" <<'EOF'
import "fbase"
pub fn faa_ok() -> Int { fbase::fbase_bad() }
EOF
wf > "$FLT_WS/bb/pion.toml" <<'EOF'
[package]
name = "fbb"
version = "0.1.0"

[dependencies]
fbase = { path = "../base" }
EOF
wf > "$FLT_WS/bb/src/lib.pion" <<'EOF'
import "fbase"
pub fn fbb_ok() -> Int { fbase::fbase_bad() }
EOF
wf > "$FLT_EXT/pion.toml" <<'EOF'
[package]
name = "fext"
version = "0.1.0"
EOF
wf > "$FLT_EXT/src/lib.pion" <<'EOF'
pub fn fext_bad() -> Int { "broken_fext" }
EOF

set +e
FLT_SLOT_BASE="$(PION_CACHE_DIR="$TMP_DIR/pc_flt_slot" "$PIONC" check --jobs 4 -p fbase -p fext --json "$FLT_WS/aa" "$FLT_EXT" "$FLT_WS/bb")"
FLT_SLOT_BASE_RC=$?
FLT_SLOT_BB="$(PION_CACHE_DIR="$TMP_DIR/pc_flt_slot" "$PIONC" check --jobs 4 -p fbb -p fext --json "$FLT_WS/aa" "$FLT_EXT" "$FLT_WS/bb")"
FLT_SLOT_BB_RC=$?
set -e
if [ "$FLT_SLOT_BASE_RC" -eq 0 ] || [ "$FLT_SLOT_BB_RC" -eq 0 ]; then
  echo "FAIL: filtered transitive slot order check should fail" >&2
  exit 1
fi
python3 -S - "$FLT_SLOT_BASE" "$FLT_SLOT_BB" <<'PY'
import json, sys
d_base = json.loads(sys.argv[1])
files_base = [x["file"] for x in d_base["diagnostics"]]
bi = [i for i, f in enumerate(files_base) if "/base/" in f or "\\base\\" in f]
ei = [i for i, f in enumerate(files_base) if "flt_slot_ext" in f]
assert len(bi) == 1 and len(ei) == 1 and bi[0] < ei[0], f"expected fbase before fext: {files_base}"

d_bb = json.loads(sys.argv[2])
files_bb = [x["file"] for x in d_bb["diagnostics"]]
bi2 = [i for i, f in enumerate(files_bb) if "/base/" in f or "\\base\\" in f]
ei2 = [i for i, f in enumerate(files_bb) if "flt_slot_ext" in f]
assert len(bi2) == 1 and len(ei2) == 1 and ei2[0] < bi2[0], f"expected fext before fbase (reached via fbb): {files_bb}"
PY

# 6h. Cross-package default-arg diagnostics (`#verify` calling `#verify_opaque`
# fn with default arg calling unverified fn) must preserve real source file/line/col
# identically across cold/warm caches and --jobs 1 vs --jobs 4 (never `.pionstub`).
VDEF_WS="$TMP_DIR/vdef_ws"
mkdir -p "$VDEF_WS/base/src" "$VDEF_WS/c1/src" "$VDEF_WS/c2/src"
wf > "$VDEF_WS/pion.toml" <<'EOF'
[workspace]
members = ["base", "c1", "c2"]
EOF
wf > "$VDEF_WS/base/pion.toml" <<'EOF'
[package]
name = "vdbase"
version = "0.1.0"
EOF
wf > "$VDEF_WS/base/src/lib.pion" <<'EOF'
pub fn plain() -> Int {
  1
}

#verify_opaque
pub fn pick(x : Int = plain()) -> Int {
  x
}
EOF
wf > "$VDEF_WS/c1/pion.toml" <<'EOF'
[package]
name = "vdc1"
version = "0.1.0"

[dependencies]
vdbase = { path = "../base" }
EOF
wf > "$VDEF_WS/c1/src/lib.pion" <<'EOF'
import "vdbase"

#verify
pub fn use1() -> Int {
  vdbase::pick()
}
EOF
wf > "$VDEF_WS/c2/pion.toml" <<'EOF'
[package]
name = "vdc2"
version = "0.1.0"

[dependencies]
vdbase = { path = "../base" }
EOF
wf > "$VDEF_WS/c2/src/lib.pion" <<'EOF'
import "vdbase"

#verify
pub fn use2() -> Int {
  vdbase::pick()
}
EOF

set +e
VD_COLD_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_vd_j1" "$PIONC" check --jobs 1 --json "$VDEF_WS")"
VD_COLD_J1_RC=$?
VD_COLD_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_vd_j4" "$PIONC" check --jobs 4 --json "$VDEF_WS")"
VD_COLD_J4_RC=$?
VD_WARM_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_vd_j1" "$PIONC" check --jobs 1 --json "$VDEF_WS")"
VD_WARM_J1_RC=$?
VD_WARM_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_vd_j4" "$PIONC" check --jobs 4 --json "$VDEF_WS")"
VD_WARM_J4_RC=$?
set -e
if [ "$VD_COLD_J1_RC" -eq 0 ] || [ "$VD_COLD_J4_RC" -eq 0 ] || [ "$VD_WARM_J1_RC" -eq 0 ] || [ "$VD_WARM_J4_RC" -eq 0 ]; then
  echo "FAIL: cross-pkg default-arg verify check should fail" >&2
  exit 1
fi
if [ "$VD_COLD_J1" != "$VD_COLD_J4" ] || [ "$VD_COLD_J1" != "$VD_WARM_J1" ] || [ "$VD_COLD_J1" != "$VD_WARM_J4" ]; then
  echo "FAIL: cross-pkg default-arg diagnostic JSON diverged across jobs/cache" >&2
  echo "cold j1: $VD_COLD_J1" >&2
  echo "cold j4: $VD_COLD_J4" >&2
  echo "warm j1: $VD_WARM_J1" >&2
  echo "warm j4: $VD_WARM_J4" >&2
  exit 1
fi
python3 -S - "$VD_COLD_J4" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is False, d
diags = d["diagnostics"]
assert len(diags) == 2, diags
for diag in diags:
    assert diag["code"] == "E_VERIFY_UNVERIFIED_CALLEE", diag
    assert not diag["file"].endswith(".pionstub"), f"leaked stub path: {diag}"
    assert diag["file"].endswith("lib.pion") and ("/base/" in diag["file"] or "\\base\\" in diag["file"]), diag
    assert diag["line"] == 6 and diag["col"] == 28, f"expected base/src/lib.pion:6:28, got {diag}"
PY

# 6i. Deep serial-chain + side-branch + tiny-leaf fan-out + DAG-width boundary
# (>64 KiB on BOTH sides of the 1.5 effective-width threshold so the 32 KiB
# volume cap cannot mask DAG-width sizing) + shared-upstream wide fan-out:
# verifies affinity scheduling, amortized cold-worker wakeup, zero deadlock,
# and byte-identical JSON across --jobs 1/2/4/auto (both clean and error paths).
DEEP_WS="$TMP_DIR/deep_affinity_ws"
NARROW_WS="$TMP_DIR/narrow_width_ws"
FANOUT_WS="$TMP_DIR/fanout_width_ws"
python3 -S - "$DEEP_WS" "$NARROW_WS" "$FANOUT_WS" <<'PY'
import os, sys

def write_ws(root, pkgs):
    os.makedirs(root, exist_ok=True)
    with open(os.path.join(root, "pion.toml"), "w") as f:
        f.write("[workspace]\nmembers = [" + ", ".join(f'"{n}"' for n, _, _ in pkgs) + "]\n")
    total_bytes = 0
    for name, deps, nfns in pkgs:
        pdir = os.path.join(root, name, "src")
        os.makedirs(pdir, exist_ok=True)
        with open(os.path.join(root, name, "pion.toml"), "w") as f:
            f.write(f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
            if deps:
                f.write("\n[dependencies]\n")
                for d in deps:
                    f.write(f'{d} = {{ path = "../{d}" }}\n')
        lines = [f'import "{d}"\n' for d in deps]
        for i in range(nfns):
            ref = f"{deps[-1]}::f_0(x)" if deps else "x"
            lines.append(f"pub fn f_{i}(x : Int) -> Int {{ let a = {ref} + {i}; let b = a * 3 - {i}; a + b }}\n")
        body = "".join(lines)
        total_bytes += len(body.encode())
        with open(os.path.join(pdir, "lib.pion"), "w") as f:
            f.write(body)
    return total_bytes

# 1. Deep chain + side branch + tiny leaves (>70 KiB, width ~1.4)
deep_bytes = write_ws(sys.argv[1], [
    ("d_root", [], 40),
    ("d_mid", ["d_root"], 80),
    ("d_heavy", ["d_root", "d_mid"], 450),
    ("d_tail", ["d_root", "d_mid", "d_heavy"], 120),
    ("d_side_a", ["d_root"], 120),
    ("d_side_b", ["d_root", "d_side_a"], 120),
    ("d_leaf_1", ["d_root", "d_mid", "d_heavy"], 2),
    ("d_leaf_2", ["d_root", "d_mid", "d_heavy"], 2),
    ("d_leaf_3", ["d_root", "d_mid", "d_heavy", "d_tail"], 2),
    ("d_leaf_4", ["d_root", "d_mid", "d_heavy", "d_tail"], 2),
])
assert deep_bytes > 65536, f"deep_ws too small: {deep_bytes}"

# 2. Narrow serial chain (>64 KiB total, 2 independent roots so serial-bottleneck
# loop enters sizing, effective width ~1.35 < 1.5 -> auto must pick 1 worker).
narrow_bytes = write_ws(sys.argv[2], [
    ("n_root", [], 40),
    ("n_side", [], 220),
    ("n_mid", ["n_root"], 260),
    ("n_heavy", ["n_root", "n_mid"], 400),
])
assert narrow_bytes > 65536, f"narrow_ws too small: {narrow_bytes}"

# 3. Wide fan-out sharing one heavy upstream (>70 KiB total, width >> 1.2 -> auto
# must spawn multiple workers and distribute leaves cleanly).
fanout_pkgs = [("f_base", [], 250), ("f_indie", [], 20)]
for i in range(24):
    fanout_pkgs.append((f"f_leaf_{i:02d}", ["f_base"], 40))
fanout_bytes = write_ws(sys.argv[3], fanout_pkgs)
assert fanout_bytes > 65536, f"fanout_ws too small: {fanout_bytes}"
PY
DEEP_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_deep_j1" "$PIONC" check --jobs 1 --json "$DEEP_WS")"
DEEP_J2="$(PION_CACHE_DIR="$TMP_DIR/pc_deep_j2" "$PIONC" check --jobs 2 --json "$DEEP_WS")"
DEEP_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_deep_j4" "$PIONC" check --jobs 4 --json "$DEEP_WS")"
DEEP_AUTO="$(PION_CACHE_DIR="$TMP_DIR/pc_deep_auto" "$PIONC" check --json "$DEEP_WS")"
if [ "$DEEP_J1" != "$DEEP_J2" ] || [ "$DEEP_J1" != "$DEEP_J4" ] || [ "$DEEP_J1" != "$DEEP_AUTO" ]; then
  echo "FAIL: deep-DAG affinity clean check diverged across jobs" >&2
  exit 1
fi
NARROW_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_narrow_j1" "$PIONC" check --jobs 1 --json "$NARROW_WS")"
NARROW_AUTO="$(PION_CACHE_DIR="$TMP_DIR/pc_narrow_auto" "$PIONC" check --json "$NARROW_WS")"
if [ "$NARROW_J1" != "$NARROW_AUTO" ]; then
  echo "FAIL: narrow-DAG auto check diverged from --jobs 1" >&2
  exit 1
fi
FAN_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_fan_j1" "$PIONC" check --jobs 1 --json "$FANOUT_WS")"
FAN_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_fan_j4" "$PIONC" check --jobs 4 --json "$FANOUT_WS")"
FAN_AUTO="$(PION_CACHE_DIR="$TMP_DIR/pc_fan_auto" "$PIONC" check --json "$FANOUT_WS")"
if [ "$FAN_J1" != "$FAN_J4" ] || [ "$FAN_J1" != "$FAN_AUTO" ]; then
  echo "FAIL: shared-upstream fan-out check diverged across jobs" >&2
  exit 1
fi
# On Linux with strace + >=2 CPUs, verify the 1.5 DAG-width boundary directly:
# narrow (>64 KiB, width ~1.35 < 1.5) spawns 0 worker threads, while fanout
# (>64 KiB, width > 2) spawns >= 2 worker threads.
if [ "$(uname -s)" = "Linux" ] && command -v strace >/dev/null 2>&1; then
  NCPU="$(nproc 2>/dev/null || echo 1)"
  if [ "$NCPU" -ge 2 ]; then
    PION_CACHE_DIR="$TMP_DIR/pc_narrow_strace" strace -f -e trace=clone,clone3 -o "$TMP_DIR/narrow_strace.log" "$PIONC" check --json "$NARROW_WS" >/dev/null
    NARROW_THR="$(grep -c "CLONE_THREAD" "$TMP_DIR/narrow_strace.log" || true)"
    if [ "$NARROW_THR" -ne 0 ]; then
      echo "FAIL: narrow >64KiB DAG (width < 1.5) spawned $NARROW_THR worker threads (expected 0)" >&2
      exit 1
    fi
    PION_CACHE_DIR="$TMP_DIR/pc_fan_strace" strace -f -e trace=clone,clone3 -o "$TMP_DIR/fan_strace.log" "$PIONC" check --json "$FANOUT_WS" >/dev/null
    FAN_THR="$(grep -c "CLONE_THREAD" "$TMP_DIR/fan_strace.log" || true)"
    if [ "$FAN_THR" -lt 2 ]; then
      echo "FAIL: wide >64KiB fan-out DAG (width > 2) spawned only $FAN_THR worker threads (expected >= 2)" >&2
      exit 1
    fi
  fi
fi
# Inject a type error into a deferred tiny leaf and confirm exact JSON parity.
printf '\npub fn bad_leaf() -> Int { "oops" }\n' >> "$DEEP_WS/d_leaf_3/src/lib.pion"
set +e
DEEP_ERR_J1="$(PION_CACHE_DIR="$TMP_DIR/pc_deep_e1" "$PIONC" check --jobs 1 --json "$DEEP_WS")"
DEEP_ERR_J1_RC=$?
DEEP_ERR_J4="$(PION_CACHE_DIR="$TMP_DIR/pc_deep_e4" "$PIONC" check --jobs 4 --json "$DEEP_WS")"
DEEP_ERR_J4_RC=$?
DEEP_ERR_AUTO="$(PION_CACHE_DIR="$TMP_DIR/pc_deep_ea" "$PIONC" check --json "$DEEP_WS")"
DEEP_ERR_AUTO_RC=$?
set -e
if [ "$DEEP_ERR_J1_RC" -eq 0 ] || [ "$DEEP_ERR_J4_RC" -eq 0 ] || [ "$DEEP_ERR_AUTO_RC" -eq 0 ]; then
  echo "FAIL: deep-DAG error check should fail" >&2
  exit 1
fi
if [ "$DEEP_ERR_J1" != "$DEEP_ERR_J4" ] || [ "$DEEP_ERR_J1" != "$DEEP_ERR_AUTO" ]; then
  echo "FAIL: deep-DAG affinity error JSON diverged across jobs" >&2
  exit 1
fi

}

default_members_cases() {
  # 1. Virtual workspace with [workspace].default-members excluding broken_c.
  DM_WS="$TMP_DIR/dm_ws"
  mkdir -p "$DM_WS/shared/src" "$DM_WS/a/src" "$DM_WS/b/src" "$DM_WS/broken_c/src"
  wf > "$DM_WS/pion.toml" <<'EOF'
[workspace]
members = ["shared", "a", "b", "broken_c"]
default-members = ["a", "b"]

[workspace.dependencies]
shared = { path = "shared" }
EOF
  wf > "$DM_WS/shared/pion.toml" <<'EOF'
[package]
name = "shared"
version = "0.1.0"
EOF
  wf > "$DM_WS/shared/src/lib.pion" <<'EOF'
pub fn magic() -> Int {
  42
}
EOF
  wf > "$DM_WS/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"

[dependencies]
shared = { workspace = true }
EOF
  wf > "$DM_WS/a/src/lib.pion" <<'EOF'
import "shared"

pub fn from_a() -> Int {
  shared::magic()
}

test "a_ok" {
  debug_assert(from_a() == 42, "a")
}
EOF
  wf > "$DM_WS/b/pion.toml" <<'EOF'
[package]
name = "b"
version = "0.1.0"
EOF
  wf > "$DM_WS/b/src/lib.pion" <<'EOF'
pub fn from_b() -> Int {
  7
}

test "b_ok" {
  debug_assert(from_b() == 7, "b")
}
EOF
  wf > "$DM_WS/broken_c/pion.toml" <<'EOF'
[package]
name = "broken_c"
version = "0.1.0"

[dependencies]
shared = { workspace = true }
EOF
  wf > "$DM_WS/broken_c/src/lib.pion" <<'EOF'
import "shared"

pub fn broken_fn() -> Int {
  let _ = shared::magic()
  "intentional_type_error"
}
EOF

  # Default root test/check/lint only touch default-members (a, b) and pass cleanly.
  DM_TEST_OUT="$("$PIONC" test --json "$DM_WS")"
  echo "$DM_TEST_OUT" | grep -q '"ok":true' || { echo "FAIL: default-members test failed: $DM_TEST_OUT" >&2; exit 1; }
  echo "$DM_TEST_OUT" | grep -q '"a_ok"' || { echo "FAIL: default-members test missing a_ok: $DM_TEST_OUT" >&2; exit 1; }
  echo "$DM_TEST_OUT" | grep -q '"b_ok"' || { echo "FAIL: default-members test missing b_ok: $DM_TEST_OUT" >&2; exit 1; }
  if echo "$DM_TEST_OUT" | grep -q 'broken_c'; then
    echo "FAIL: default-members test unexpectedly touched broken_c: $DM_TEST_OUT" >&2
    exit 1
  fi

  DM_CHECK_OUT="$("$PIONC" check --json "$DM_WS")"
  echo "$DM_CHECK_OUT" | grep -q '"ok":true' || { echo "FAIL: default-members check failed: $DM_CHECK_OUT" >&2; exit 1; }

  DM_LINT_OUT="$("$PIONC" lint --json "$DM_WS")"
  echo "$DM_LINT_OUT" | grep -q '"ok":true' || { echo "FAIL: default-members lint failed: $DM_LINT_OUT" >&2; exit 1; }

  # Explicit -p broken_c inherits [workspace.dependencies] and fails with broken_c's type error (not missing shared dep).
  set +e
  DM_CHK_C="$("$PIONC" check -p broken_c --json "$DM_WS" 2>&1)"
  DM_CHK_C_RC=$?
  DM_TST_C="$("$PIONC" test -p broken_c --json "$DM_WS" 2>&1)"
  DM_TST_C_RC=$?
  DM_TST_ALL="$("$PIONC" test --workspace --json "$DM_WS" 2>&1)"
  DM_TST_ALL_RC=$?
  DM_CHK_ALL="$("$PIONC" check --workspace --json "$DM_WS" 2>&1)"
  DM_CHK_ALL_RC=$?
  DM_LNT_ALL="$("$PIONC" lint --workspace --json "$DM_WS" 2>&1)"
  DM_LNT_ALL_RC=$?
  DM_TST_CONFLICT="$("$PIONC" test --workspace -p a --json "$DM_WS" 2>&1)"
  DM_TST_CONFLICT_RC=$?
  DM_CHK_CONFLICT="$("$PIONC" check --workspace -p a --json "$DM_WS" 2>&1)"
  DM_CHK_CONFLICT_RC=$?
  DM_SRV_CONFLICT="$("$PIONC" check --server --workspace "$DM_WS" 2>&1)"
  DM_SRV_CONFLICT_RC=$?
  set -e
  [ "$DM_CHK_C_RC" -ne 0 ] || { echo "FAIL: check -p broken_c must fail" >&2; exit 1; }
  echo "$DM_CHK_C" | grep -q 'E_TYPE_MISMATCH' || { echo "FAIL: check -p broken_c should report E_TYPE_MISMATCH (proving workspace dep inheritance): $DM_CHK_C" >&2; exit 1; }
  [ "$DM_TST_C_RC" -ne 0 ] || { echo "FAIL: test -p broken_c must fail" >&2; exit 1; }
  [ "$DM_TST_ALL_RC" -ne 0 ] || { echo "FAIL: test --workspace must fail on broken_c" >&2; exit 1; }
  [ "$DM_CHK_ALL_RC" -ne 0 ] || { echo "FAIL: check --workspace must fail on broken_c" >&2; exit 1; }
  [ "$DM_LNT_ALL_RC" -ne 0 ] || { echo "FAIL: lint --workspace must fail on broken_c" >&2; exit 1; }
  [ "$DM_TST_CONFLICT_RC" -ne 0 ] || { echo "FAIL: test --workspace -p must fail" >&2; exit 1; }
  echo "$DM_TST_CONFLICT" | grep -q 'mutually exclusive' || { echo "FAIL: test --workspace -p error text: $DM_TST_CONFLICT" >&2; exit 1; }
  [ "$DM_CHK_CONFLICT_RC" -ne 0 ] || { echo "FAIL: check --workspace -p must fail" >&2; exit 1; }
  echo "$DM_CHK_CONFLICT" | grep -q 'mutually exclusive' || { echo "FAIL: check --workspace -p error text: $DM_CHK_CONFLICT" >&2; exit 1; }
  [ "$DM_SRV_CONFLICT_RC" -ne 0 ] || { echo "FAIL: check --server --workspace must fail" >&2; exit 1; }

  # --workspace --exclude broken_c passes for both test and check.
  DM_TST_EXCL="$("$PIONC" test --workspace --exclude broken_c --json "$DM_WS")"
  echo "$DM_TST_EXCL" | grep -q '"ok":true' || { echo "FAIL: test --workspace --exclude broken_c failed: $DM_TST_EXCL" >&2; exit 1; }
  DM_CHK_EXCL="$("$PIONC" check --workspace --exclude broken_c --json "$DM_WS")"
  echo "$DM_CHK_EXCL" | grep -q '"ok":true' || { echo "FAIL: check --workspace --exclude broken_c failed: $DM_CHK_EXCL" >&2; exit 1; }

  # 2. Hybrid workspace with default-members = ["."] vs ["sub"], plus fail-closed non-member / zero-match glob.
  HYB_WS="$TMP_DIR/hyb_dm_ws"
  mkdir -p "$HYB_WS/src" "$HYB_WS/sub/src" "$HYB_WS/outside/src"
  wf > "$HYB_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root"
version = "0.1.0"

[workspace]
members = ["sub"]
default-members = ["."]
EOF
  wf > "$HYB_WS/src/lib.pion" <<'EOF'
test "hyb_root_ok" {
  debug_assert(1 + 1 == 2, "root")
}
EOF
  wf > "$HYB_WS/sub/pion.toml" <<'EOF'
[package]
name = "hyb_sub"
version = "0.1.0"
EOF
  wf > "$HYB_WS/sub/src/lib.pion" <<'EOF'
test "hyb_sub_ok" {
  debug_assert(2 + 2 == 4, "sub")
}
EOF
  wf > "$HYB_WS/outside/pion.toml" <<'EOF'
[package]
name = "outside"
version = "0.1.0"
EOF
  wf > "$HYB_WS/outside/src/lib.pion" <<'EOF'
pub fn x() -> Int { 1 }
EOF

  HYB_DOT="$("$PIONC" test --json "$HYB_WS")"
  echo "$HYB_DOT" | grep -q '"hyb_root_ok"' || { echo "FAIL: hybrid default-members [\".\"] missing root test: $HYB_DOT" >&2; exit 1; }
  if echo "$HYB_DOT" | grep -q '"hyb_sub_ok"'; then
    echo "FAIL: hybrid default-members [\".\"] unexpectedly ran sub test: $HYB_DOT" >&2
    exit 1
  fi
  HYB_ALL="$("$PIONC" test --workspace --json "$HYB_WS")"
  echo "$HYB_ALL" | grep -q '"hyb_root_ok"' && echo "$HYB_ALL" | grep -q '"hyb_sub_ok"' || { echo "FAIL: hybrid --workspace missing tests: $HYB_ALL" >&2; exit 1; }

  # Switch default-members to ["sub"] (excluding hybrid root ".").
  wf > "$HYB_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root"
version = "0.1.0"

[workspace]
members = ["sub"]
default-members = ["sub"]
EOF
  HYB_SUB="$("$PIONC" test --json "$HYB_WS")"
  echo "$HYB_SUB" | grep -q '"hyb_sub_ok"' || { echo "FAIL: hybrid default-members [\"sub\"] missing sub test: $HYB_SUB" >&2; exit 1; }
  if echo "$HYB_SUB" | grep -q '"hyb_root_ok"'; then
    echo "FAIL: hybrid default-members [\"sub\"] unexpectedly ran root test: $HYB_SUB" >&2
    exit 1
  fi

  # Non-member path in default-members must fail-closed.
  wf > "$HYB_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root"
version = "0.1.0"

[workspace]
members = ["sub"]
default-members = ["outside"]
EOF
  set +e
  HYB_NONMEM="$("$PIONC" check --json "$HYB_WS" 2>&1)"
  HYB_NONMEM_RC=$?
  set -e
  [ "$HYB_NONMEM_RC" -ne 0 ] || { echo "FAIL: non-member default-members must fail" >&2; exit 1; }
  echo "$HYB_NONMEM" | grep -q 'not a member of \[workspace\].members' || { echo "FAIL: unexpected non-member error: $HYB_NONMEM" >&2; exit 1; }

  # Zero-match glob in default-members must fail-closed.
  wf > "$HYB_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root"
version = "0.1.0"

[workspace]
members = ["sub"]
default-members = ["nomatch/*"]
EOF
  set +e
  HYB_ZERO="$("$PIONC" check --json "$HYB_WS" 2>&1)"
  HYB_ZERO_RC=$?
  set -e
  [ "$HYB_ZERO_RC" -ne 0 ] || { echo "FAIL: zero-match glob default-members must fail" >&2; exit 1; }
  echo "$HYB_ZERO" | grep -q 'matched no workspace members' || { echo "FAIL: unexpected zero-match error: $HYB_ZERO" >&2; exit 1; }

  # 3. Virtual workspace pionc build auto-selects unique fn main within default-members.
  BIN_WS="$TMP_DIR/bin_dm_ws"
  mkdir -p "$BIN_WS/app_default/src" "$BIN_WS/app_other/src"
  wf > "$BIN_WS/pion.toml" <<'EOF'
[workspace]
members = ["app_default", "app_other"]
default-members = ["app_default"]
EOF
  wf > "$BIN_WS/app_default/pion.toml" <<'EOF'
[package]
name = "app_default"
version = "0.1.0"
EOF
  wf > "$BIN_WS/app_default/src/main.pion" <<'EOF'
fn main(w : World) -> Unit {
  io_println(w, "from_app_default")
}
EOF
  wf > "$BIN_WS/app_other/pion.toml" <<'EOF'
[package]
name = "app_other"
version = "0.1.0"
EOF
  wf > "$BIN_WS/app_other/src/main.pion" <<'EOF'
fn main(w : World) -> Unit {
  io_println(w, "from_app_other")
}
EOF
  "$PIONC" build "$BIN_WS" -o "$TMP_DIR/dm_default_bin"
  [ "$("$TMP_DIR/dm_default_bin")" = "from_app_default" ] || { echo "FAIL: virtual workspace build did not pick default-member main" >&2; exit 1; }
  "$PIONC" build -p app_other "$BIN_WS" -o "$TMP_DIR/dm_other_bin"
  [ "$("$TMP_DIR/dm_other_bin")" = "from_app_other" ] || { echo "FAIL: build -p app_other failed" >&2; exit 1; }

  # 4. [P0-1] Partial default-members load preserves non-default git deps in pion.lock and passes --locked / --offline.
  DM_GIT_SRC="$TMP_DIR/dm_git_src"
  mkdir -p "$DM_GIT_SRC/src"
  wf > "$DM_GIT_SRC/pion.toml" <<'EOF'
[package]
name = "gdep"
version = "0.1.0"
EOF
  wf > "$DM_GIT_SRC/src/lib.pion" <<'EOF'
pub fn gval() -> Int { 99 }
EOF
  (cd "$DM_GIT_SRC" && git_fixture_init . && git add -A && git -c user.email="test@example.com" -c user.name="Test" commit -q -m "init")
  LOCK_WS="$TMP_DIR/lock_dm_ws"
  mkdir -p "$LOCK_WS/a/src" "$LOCK_WS/b/src"
  wf > "$LOCK_WS/pion.toml" <<EOF
[workspace]
members = ["a", "b"]
default-members = ["a"]
EOF
  wf > "$LOCK_WS/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
  wf > "$LOCK_WS/a/src/lib.pion" <<'EOF'
test "lock_a_ok" { debug_assert(1 == 1, "a") }
EOF
  wf > "$LOCK_WS/b/pion.toml" <<EOF
[package]
name = "b"
version = "0.1.0"

[dependencies]
gdep = { git = "file://$DM_GIT_SRC" }
EOF
  wf > "$LOCK_WS/b/src/lib.pion" <<'EOF'
import "gdep"
pub fn use_gdep() -> Int { gdep::gval() }
EOF
  "$PIONC" fetch "$LOCK_WS" >/dev/null
  cp "$LOCK_WS/pion.lock" "$TMP_DIR/lock_dm_before.lock"
  grep -q 'gdep' "$TMP_DIR/lock_dm_before.lock" || { echo "FAIL: pion.lock missing gdep after fetch" >&2; exit 1; }
  "$PIONC" test --json "$LOCK_WS" | grep -q '"ok":true' || { echo "FAIL: lock_ws default test failed" >&2; exit 1; }
  cmp -s "$LOCK_WS/pion.lock" "$TMP_DIR/lock_dm_before.lock" || { echo "FAIL: default-members test mutated pion.lock" >&2; exit 1; }
  "$PIONC" check --locked --offline --json "$LOCK_WS" | grep -q '"ok":true' || { echo "FAIL: lock_ws check --locked --offline failed" >&2; exit 1; }
  "$PIONC" test --locked --offline --json "$LOCK_WS" | grep -q '"ok":true' || { echo "FAIL: lock_ws test --locked --offline failed" >&2; exit 1; }

  # 5. [P0-2] check --fix --workspace and lint --fix --workspace verify across all members.
  FIX_WS="$TMP_DIR/fix_dm_ws"
  mkdir -p "$FIX_WS/a/src" "$FIX_WS/b/src"
  wf > "$FIX_WS/pion.toml" <<'EOF'
[workspace]
members = ["a", "b"]
default-members = ["a"]
EOF
  wf > "$FIX_WS/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
  wf > "$FIX_WS/a/src/lib.pion" <<'EOF'
pub fn ok_a() -> Int { 1 }
EOF
  wf > "$FIX_WS/b/pion.toml" <<'EOF'
[package]
name = "b"
version = "0.1.0"
EOF
  wf > "$FIX_WS/b/src/lib.pion" <<'EOF'
pub fn fix_me() {
  1
}
pub fn still_bad() -> Int {
  unknown_sym_xyz
}
EOF
  set +e
  FIX_CHK_OUT="$("$PIONC" check --fix --workspace --json "$FIX_WS" 2>&1)"
  FIX_CHK_RC=$?
  set -e
  [ "$FIX_CHK_RC" -ne 0 ] || { echo "FAIL: check --fix --workspace must not report fake green when b still has error: $FIX_CHK_OUT" >&2; exit 1; }
  echo "$FIX_CHK_OUT" | grep -q '"ok":false' || { echo "FAIL: check --fix --workspace should have ok:false: $FIX_CHK_OUT" >&2; exit 1; }
  grep -q 'pub fn fix_me() -> Int' "$FIX_WS/b/src/lib.pion" || { echo "FAIL: check --fix --workspace did not apply machine fix in b" >&2; exit 1; }

  wf > "$FIX_WS/b/src/lib.pion" <<'EOF'
pub fn lint_b(m : Map[String, Int]) -> Int {
  let mut s = ""
  let mut i = 0
  while i < 3 {
    s = s + "x"
    i = i + 1
  }
  s.length() + m.keys().length()
}
EOF
  set +e
  FIX_LNT_OUT="$("$PIONC" lint --fix --workspace --json "$FIX_WS" 2>&1)"
  FIX_LNT_RC=$?
  set -e
  [ "$FIX_LNT_RC" -ne 0 ] || { echo "FAIL: lint --fix --workspace must not report fake green when b still has L_STRING_CONCAT_IN_LOOP: $FIX_LNT_OUT" >&2; exit 1; }
  echo "$FIX_LNT_OUT" | grep -q 'L_STRING_CONCAT_IN_LOOP' || { echo "FAIL: lint --fix --workspace missing L_STRING_CONCAT_IN_LOOP from b: $FIX_LNT_OUT" >&2; exit 1; }
  grep -q 'm.length()' "$FIX_WS/b/src/lib.pion" || { echo "FAIL: lint --fix --workspace did not apply L_MAP_KEYS_LENGTH fix in b" >&2; exit 1; }

  # 6. [P1-3] test/check -p a isolates broken/offline non-default member.
  ISO_WS="$TMP_DIR/iso_dm_ws"
  mkdir -p "$ISO_WS/a/src" "$ISO_WS/bad_dep_c/src"
  wf > "$ISO_WS/pion.toml" <<'EOF'
[workspace]
members = ["a", "bad_dep_c"]
default-members = ["a"]
EOF
  wf > "$ISO_WS/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
  wf > "$ISO_WS/a/src/lib.pion" <<'EOF'
test "iso_a_ok" { debug_assert(1 == 1, "iso") }
EOF
  wf > "$ISO_WS/bad_dep_c/pion.toml" <<'EOF'
[package]
name = "bad_dep_c"
version = "0.1.0"

[dependencies]
missing_dep = { path = "../no_such_dep_dir_xyz" }
EOF
  wf > "$ISO_WS/bad_dep_c/src/lib.pion" <<'EOF'
pub fn c() -> Int { 0 }
EOF
  "$PIONC" test -p a --json "$ISO_WS" | grep -q '"ok":true' || { echo "FAIL: test -p a was broken by unrelated non-default member" >&2; exit 1; }
  "$PIONC" check -p a --json "$ISO_WS" | grep -q '"ok":true' || { echo "FAIL: check -p a was broken by unrelated non-default member" >&2; exit 1; }
  set +e
  "$PIONC" test -p bad_dep_c --json "$ISO_WS" >/dev/null 2>&1
  ISO_C_RC=$?
  set -e
  [ "$ISO_C_RC" -ne 0 ] || { echo "FAIL: test -p bad_dep_c must fail" >&2; exit 1; }

  # 7. [P1-4] Multi-target (ws ws/extra and ws/extra ws) in both orders.
  mkdir -p "$DM_WS/extra_d/src"
  wf > "$DM_WS/pion.toml" <<'EOF'
[workspace]
members = ["shared", "a", "b", "broken_c", "extra_d"]
default-members = ["a", "b"]

[workspace.dependencies]
shared = { path = "shared" }
EOF
  wf > "$DM_WS/extra_d/pion.toml" <<'EOF'
[package]
name = "extra_d"
version = "0.1.0"
EOF
  wf > "$DM_WS/extra_d/src/lib.pion" <<'EOF'
test "extra_d_ok" { debug_assert(3 == 3, "d") }
EOF
  MT_AB_D="$("$PIONC" test --json "$DM_WS" "$DM_WS/extra_d")"
  echo "$MT_AB_D" | grep -q '"a_ok"' && echo "$MT_AB_D" | grep -q '"b_ok"' && echo "$MT_AB_D" | grep -q '"extra_d_ok"' || { echo "FAIL: multi-target (ws ws/extra_d) missed tests: $MT_AB_D" >&2; exit 1; }
  MT_D_AB="$("$PIONC" test --json "$DM_WS/extra_d" "$DM_WS")"
  echo "$MT_D_AB" | grep -q '"a_ok"' && echo "$MT_D_AB" | grep -q '"b_ok"' && echo "$MT_D_AB" | grep -q '"extra_d_ok"' || { echo "FAIL: multi-target (ws/extra_d ws) missed tests: $MT_D_AB" >&2; exit 1; }
  set +e
  "$PIONC" test --json "$DM_WS" "$DM_WS/broken_c" >/dev/null 2>&1
  MT_BROKEN_1=$?
  "$PIONC" test --json "$DM_WS/broken_c" "$DM_WS" >/dev/null 2>&1
  MT_BROKEN_2=$?
  "$PIONC" check --json "$DM_WS" "$DM_WS/broken_c" >/dev/null 2>&1
  MT_BROKEN_3=$?
  "$PIONC" check --json "$DM_WS/broken_c" "$DM_WS" >/dev/null 2>&1
  MT_BROKEN_4=$?
  set -e
  [ "$MT_BROKEN_1" -ne 0 ] && [ "$MT_BROKEN_2" -ne 0 ] && [ "$MT_BROKEN_3" -ne 0 ] && [ "$MT_BROKEN_4" -ne 0 ] || { echo "FAIL: multi-target with broken_c must fail in both orders" >&2; exit 1; }

  # 8. [P1-5] Single glob zero-match alongside valid entry + parent/abs path rejection.
  wf > "$HYB_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root"
version = "0.1.0"

[workspace]
members = ["sub"]
default-members = ["sub", "nomatch/*"]
EOF
  set +e
  HYB_ONE_ZERO="$("$PIONC" check --json "$HYB_WS" 2>&1)"
  HYB_ONE_ZERO_RC=$?
  set -e
  [ "$HYB_ONE_ZERO_RC" -ne 0 ] || { echo "FAIL: single zero-match glob in default-members must fail" >&2; exit 1; }
  echo "$HYB_ONE_ZERO" | grep -q 'matched no workspace members' || { echo "FAIL: unexpected single-glob error: $HYB_ONE_ZERO" >&2; exit 1; }

  wf > "$HYB_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root"
version = "0.1.0"

[workspace]
members = ["sub"]
default-members = ["../outside"]
EOF
  set +e
  HYB_DOTDOT="$("$PIONC" check --json "$HYB_WS" 2>&1)"
  HYB_DOTDOT_RC=$?
  set -e
  [ "$HYB_DOTDOT_RC" -ne 0 ] || { echo "FAIL: .. in default-members must fail" >&2; exit 1; }
  echo "$HYB_DOTDOT" | grep -q 'relative path inside the workspace' || { echo "FAIL: unexpected .. error: $HYB_DOTDOT" >&2; exit 1; }

  # 9. [P1-6] --workspace elevates from member subdir and fails closed on standalone package.
  SUB_WS_EXCL="$("$PIONC" test --workspace --exclude broken_c --json "$DM_WS/a")"
  echo "$SUB_WS_EXCL" | grep -q '"a_ok"' && echo "$SUB_WS_EXCL" | grep -q '"b_ok"' && echo "$SUB_WS_EXCL" | grep -q '"extra_d_ok"' || { echo "FAIL: test --workspace from member subdir did not elevate: $SUB_WS_EXCL" >&2; exit 1; }
  set +e
  "$PIONC" test --workspace --json "$DM_WS/a" >/dev/null 2>&1
  SUB_T_RC=$?
  "$PIONC" check --workspace --json "$DM_WS/a" >/dev/null 2>&1
  SUB_C_RC=$?
  "$PIONC" lint --workspace --json "$DM_WS/a" >/dev/null 2>&1
  SUB_L_RC=$?
  set -e
  [ "$SUB_T_RC" -ne 0 ] && [ "$SUB_C_RC" -ne 0 ] && [ "$SUB_L_RC" -ne 0 ] || { echo "FAIL: --workspace from member subdir must elevate and hit broken_c" >&2; exit 1; }

  SOLO_PKG="$TMP_DIR/solo_dm_pkg"
  mkdir -p "$SOLO_PKG/src"
  wf > "$SOLO_PKG/pion.toml" <<'EOF'
[package]
name = "solo"
version = "0.1.0"
EOF
  wf > "$SOLO_PKG/src/lib.pion" <<'EOF'
test "solo_ok" { debug_assert(1 == 1, "solo") }
EOF
  set +e
  SOLO_T="$("$PIONC" test --workspace --json "$SOLO_PKG" 2>&1)"
  SOLO_T_RC=$?
  SOLO_C="$("$PIONC" check --workspace --json "$SOLO_PKG" 2>&1)"
  SOLO_C_RC=$?
  SOLO_L="$("$PIONC" lint --workspace --json "$SOLO_PKG" 2>&1)"
  SOLO_L_RC=$?
  set -e
  [ "$SOLO_T_RC" -ne 0 ] && [ "$SOLO_C_RC" -ne 0 ] && [ "$SOLO_L_RC" -ne 0 ] || { echo "FAIL: --workspace on standalone package must fail closed" >&2; exit 1; }
  echo "$SOLO_T" | grep -q -- '--workspace needs a pion.toml workspace' || { echo "FAIL: solo test --workspace msg: $SOLO_T" >&2; exit 1; }
  echo "$SOLO_C" | grep -q -- '--workspace needs a pion.toml workspace' || { echo "FAIL: solo check --workspace msg: $SOLO_C" >&2; exit 1; }
  echo "$SOLO_L" | grep -q -- '--workspace needs a pion.toml workspace' || { echo "FAIL: solo lint --workspace msg: $SOLO_L" >&2; exit 1; }

  # 10. [P2-7] Hybrid workspace build omits "." when default-members = ["sub_bin"].
  HYB_BIN_WS="$TMP_DIR/hyb_bin_dm_ws"
  mkdir -p "$HYB_BIN_WS/src" "$HYB_BIN_WS/sub_bin/src"
  wf > "$HYB_BIN_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root_bin"
version = "0.1.0"

[workspace]
members = ["sub_bin"]
default-members = ["sub_bin"]
EOF
  wf > "$HYB_BIN_WS/src/main.pion" <<'EOF'
fn main(w : World) -> Unit {
  io_println(w, "from_hyb_root")
}
EOF
  wf > "$HYB_BIN_WS/sub_bin/pion.toml" <<'EOF'
[package]
name = "sub_bin"
version = "0.1.0"
EOF
  wf > "$HYB_BIN_WS/sub_bin/src/main.pion" <<'EOF'
fn main(w : World) -> Unit {
  io_println(w, "from_sub_bin")
}
EOF
  "$PIONC" build "$HYB_BIN_WS" -o "$TMP_DIR/hyb_sub_out"
  [ "$("$TMP_DIR/hyb_sub_out")" = "from_sub_bin" ] || { echo "FAIL: hybrid build omitting '.' did not build sub_bin" >&2; exit 1; }
  wf > "$HYB_BIN_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root_bin"
version = "0.1.0"

[workspace]
members = ["sub_bin"]
default-members = ["."]
EOF
  "$PIONC" build "$HYB_BIN_WS" -o "$TMP_DIR/hyb_root_out"
  [ "$("$TMP_DIR/hyb_root_out")" = "from_hyb_root" ] || { echo "FAIL: hybrid build with '.' did not build root" >&2; exit 1; }

  # 11. [P2-8] Invalid default-members is rejected even under --workspace and -p.
  wf > "$HYB_WS/pion.toml" <<'EOF'
[package]
name = "hyb_root"
version = "0.1.0"

[workspace]
members = ["sub"]
default-members = ["outside"]
EOF
  set +e
  BAD_DM_WS_T="$("$PIONC" test --workspace --json "$HYB_WS" 2>&1)"
  BAD_DM_WS_T_RC=$?
  BAD_DM_WS_C="$("$PIONC" check --workspace --json "$HYB_WS" 2>&1)"
  BAD_DM_WS_C_RC=$?
  BAD_DM_P_T="$("$PIONC" test -p hyb_sub --json "$HYB_WS" 2>&1)"
  BAD_DM_P_T_RC=$?
  BAD_DM_P_B="$("$PIONC" build -p hyb_sub "$HYB_WS" -o "$TMP_DIR/bad_dm_b" 2>&1)"
  BAD_DM_P_B_RC=$?
  set -e
  [ "$BAD_DM_WS_T_RC" -ne 0 ] && [ "$BAD_DM_WS_C_RC" -ne 0 ] && [ "$BAD_DM_P_T_RC" -ne 0 ] && [ "$BAD_DM_P_B_RC" -ne 0 ] || { echo "FAIL: invalid default-members must be rejected under --workspace and -p" >&2; exit 1; }
  echo "$BAD_DM_WS_T" | grep -q 'not a member of \[workspace\].members' || { echo "FAIL: --workspace bad default-members error: $BAD_DM_WS_T" >&2; exit 1; }

  # 12. [R2-1] Standalone package build --locked rejects stale pion.lock after removing a git dep, and build prunes it.
  SOLO_LOCK_PKG="$TMP_DIR/solo_lock_pkg"
  mkdir -p "$SOLO_LOCK_PKG/src"
  wf > "$SOLO_LOCK_PKG/pion.toml" <<EOF
[package]
name = "solo_lock"
version = "0.1.0"

[dependencies]
gdep = { git = "file://$DM_GIT_SRC" }
EOF
  wf > "$SOLO_LOCK_PKG/src/main.pion" <<'EOF'
import "gdep"
fn main(w : World) -> Unit {
  io_println(w, gdep::gval().to_string())
}
EOF
  "$PIONC" build "$SOLO_LOCK_PKG" -o "$TMP_DIR/solo_lock_bin1"
  grep -q 'gdep' "$SOLO_LOCK_PKG/pion.lock" || { echo "FAIL: solo_lock pion.lock missing gdep" >&2; exit 1; }
  # Remove git dep from standalone package.
  wf > "$SOLO_LOCK_PKG/pion.toml" <<'EOF'
[package]
name = "solo_lock"
version = "0.1.0"
EOF
  wf > "$SOLO_LOCK_PKG/src/main.pion" <<'EOF'
fn main(w : World) -> Unit {
  io_println(w, "no_dep")
}
EOF
  set +e
  SOLO_LOCKED_OUT="$("$PIONC" build --locked "$SOLO_LOCK_PKG" -o "$TMP_DIR/solo_lock_bin2" 2>&1)"
  SOLO_LOCKED_RC=$?
  set -e
  [ "$SOLO_LOCKED_RC" -ne 0 ] || { echo "FAIL: standalone build --locked must fail after removing dep" >&2; exit 1; }
  echo "$SOLO_LOCKED_OUT" | grep -q 'pion.lock is out of date' || { echo "FAIL: standalone build --locked error: $SOLO_LOCKED_OUT" >&2; exit 1; }
  "$PIONC" build "$SOLO_LOCK_PKG" -o "$TMP_DIR/solo_lock_bin2"
  if grep -q 'gdep' "$SOLO_LOCK_PKG/pion.lock"; then
    echo "FAIL: standalone build did not prune stale gdep from pion.lock" >&2
    exit 1
  fi

  # 13. [R2-2] Workspace with default-members = [] surfaces exact manifest line error under --workspace (not "needs a pion.toml workspace").
  EMPTY_DM_WS="$TMP_DIR/empty_dm_ws"
  mkdir -p "$EMPTY_DM_WS/a/src"
  wf > "$EMPTY_DM_WS/pion.toml" <<'EOF'
[workspace]
members = ["a"]
default-members = []
EOF
  wf > "$EMPTY_DM_WS/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
  wf > "$EMPTY_DM_WS/a/src/lib.pion" <<'EOF'
pub fn ok() -> Int { 1 }
EOF
  set +e
  EDM_C="$("$PIONC" check --workspace --json "$EMPTY_DM_WS" 2>&1)"
  EDM_C_RC=$?
  EDM_T="$("$PIONC" test --workspace --json "$EMPTY_DM_WS" 2>&1)"
  EDM_T_RC=$?
  EDM_L="$("$PIONC" lint --workspace --json "$EMPTY_DM_WS" 2>&1)"
  EDM_L_RC=$?
  set -e
  [ "$EDM_C_RC" -ne 0 ] && [ "$EDM_T_RC" -ne 0 ] && [ "$EDM_L_RC" -ne 0 ] || { echo "FAIL: empty default-members --workspace must fail" >&2; exit 1; }
  echo "$EDM_C" | grep -q 'pion.toml line 3' || { echo "FAIL: check --workspace swallowed parse error: $EDM_C" >&2; exit 1; }
  echo "$EDM_T" | grep -q 'pion.toml line 3' || { echo "FAIL: test --workspace swallowed parse error: $EDM_T" >&2; exit 1; }
  echo "$EDM_L" | grep -q 'pion.toml line 3' || { echo "FAIL: lint --workspace swallowed parse error: $EDM_L" >&2; exit 1; }

  # 14. Partial default-members load warns when keeping a stale earlier rev, and
  # `--locked --workspace` hints include both `pionc fetch` and `--workspace`.
  STALE_DEP_REPO="$TMP_DIR/stale_dm_dep"
  mkdir -p "$STALE_DEP_REPO/src"
  wf > "$STALE_DEP_REPO/pion.toml" <<'EOF'
[package]
name = "stale_dep"
version = "0.1.0"
EOF
  wf > "$STALE_DEP_REPO/src/lib.pion" <<'EOF'
pub fn ver() -> Int { 1 }
EOF
  (cd "$STALE_DEP_REPO" && git_fixture_init . && git add -A && git -c user.email="test@example.com" -c user.name="Test" commit -q -m "v1")
  STALE_REV1="$(git -C "$STALE_DEP_REPO" rev-parse HEAD)"
  wf > "$STALE_DEP_REPO/src/lib.pion" <<'EOF'
pub fn ver() -> Int { 2 }
EOF
  (cd "$STALE_DEP_REPO" && git add -A && git -c user.email="test@example.com" -c user.name="Test" commit -q -m "v2")
  STALE_REV2="$(git -C "$STALE_DEP_REPO" rev-parse HEAD)"

  STALE_WS="$TMP_DIR/stale_dm_ws"
  mkdir -p "$STALE_WS/a/src" "$STALE_WS/b/src"
  wf > "$STALE_WS/pion.toml" <<'EOF'
[workspace]
members = ["a", "b"]
default-members = ["a"]
EOF
  wf > "$STALE_WS/a/pion.toml" <<EOF
[package]
name = "a"
version = "0.1.0"

[dependencies]
stale_dep = { git = "file://$STALE_DEP_REPO", rev = "$STALE_REV1" }
EOF
  wf > "$STALE_WS/a/src/lib.pion" <<'EOF'
import "stale_dep"
pub fn use_ver() -> Int { stale_dep::ver() }
EOF
  wf > "$STALE_WS/b/pion.toml" <<'EOF'
[package]
name = "b"
version = "0.1.0"
EOF
  wf > "$STALE_WS/b/src/lib.pion" <<'EOF'
pub fn ok_b() -> Int { 1 }
EOF
  "$PIONC" fetch "$STALE_WS" >/dev/null
  grep -q "$STALE_REV1" "$STALE_WS/pion.lock" || { echo "FAIL: initial fetch missing rev1" >&2; exit 1; }

  wf > "$STALE_WS/a/pion.toml" <<EOF
[package]
name = "a"
version = "0.1.0"

[dependencies]
stale_dep = { git = "file://$STALE_DEP_REPO", rev = "$STALE_REV2" }
EOF
  "$PIONC" check "$STALE_WS" >"$TMP_DIR/stale_chk.out" 2>"$TMP_DIR/stale_chk.err" || {
    echo "FAIL: default-members check after rev bump failed: $(cat "$TMP_DIR/stale_chk.err")" >&2
    exit 1
  }
  grep -q "$STALE_REV1" "$STALE_WS/pion.lock" || { echo "FAIL: partial check unexpectedly dropped rev1" >&2; exit 1; }
  grep -q "$STALE_REV2" "$STALE_WS/pion.lock" || { echo "FAIL: partial check missing rev2" >&2; exit 1; }
  STALE_NOTE="note: $STALE_WS/pion.lock kept 1 stale entry(s) for earlier rev(s) because only part of the workspace was loaded; run \`pionc fetch\` to prune stale entries"
  grep -Fq "$STALE_NOTE" "$TMP_DIR/stale_chk.err" || {
    echo "FAIL: partial check stderr missing stale note (want: $STALE_NOTE): $(cat "$TMP_DIR/stale_chk.err")" >&2
    exit 1
  }

  set +e
  STALE_LOCKED_OUT="$("$PIONC" check --locked --workspace "$STALE_WS" 2>&1)"
  STALE_LOCKED_RC=$?
  STALE_DEV_LOCKED_OUT="$("$PIONC" check --include-tests --locked --workspace "$STALE_WS" 2>&1)"
  STALE_DEV_LOCKED_RC=$?
  set -e
  [ "$STALE_LOCKED_RC" -ne 0 ] || { echo "FAIL: check --locked --workspace must reject stale rev1" >&2; exit 1; }
  echo "$STALE_LOCKED_OUT" | grep -Fq 'pionc fetch' || { echo "FAIL: --locked --workspace missing pionc fetch hint: $STALE_LOCKED_OUT" >&2; exit 1; }
  echo "$STALE_LOCKED_OUT" | grep -Fq -- '--workspace' || { echo "FAIL: --locked --workspace missing --workspace hint: $STALE_LOCKED_OUT" >&2; exit 1; }
  [ "$STALE_DEV_LOCKED_RC" -ne 0 ] || { echo "FAIL: check --include-tests --locked --workspace must reject stale rev1" >&2; exit 1; }
  echo "$STALE_DEV_LOCKED_OUT" | grep -Fq 'pionc fetch' || { echo "FAIL: dev --locked --workspace missing pionc fetch hint: $STALE_DEV_LOCKED_OUT" >&2; exit 1; }
  echo "$STALE_DEV_LOCKED_OUT" | grep -Fq 'pionc check --include-tests --workspace' || { echo "FAIL: dev --locked --workspace missing --workspace dev hint: $STALE_DEV_LOCKED_OUT" >&2; exit 1; }

  "$PIONC" fetch "$STALE_WS" >"$TMP_DIR/stale_fetch.out" 2>"$TMP_DIR/stale_fetch.err" || {
    echo "FAIL: pionc fetch failed: $(cat "$TMP_DIR/stale_fetch.err")" >&2
    exit 1
  }
  grep -q "$STALE_REV2" "$STALE_WS/pion.lock" || { echo "FAIL: fetch missing rev2" >&2; exit 1; }
  if grep -q "$STALE_REV1" "$STALE_WS/pion.lock"; then
    echo "FAIL: fetch did not prune stale rev1: $(cat "$STALE_WS/pion.lock")" >&2
    exit 1
  fi
  if grep -Fq 'stale entry(s)' "$TMP_DIR/stale_fetch.err"; then
    echo "FAIL: fetch unexpectedly emitted stale note: $(cat "$TMP_DIR/stale_fetch.err")" >&2
    exit 1
  fi
  "$PIONC" check --locked --workspace "$STALE_WS" >/dev/null || {
    echo "FAIL: check --locked --workspace failed after fetch" >&2
    exit 1
  }
}

# Both path|v61049|shared and path|v76393|shared hash to 9b119736
# in the first eight hex digits. Ordinary same-name sources stay distinct.
canonical_collision() {
  root="$TMP_DIR/collision"
  for pkg in root left right v61049 v76393; do
    dir="$root/$pkg"
    name="$pkg"
    case "$pkg" in
      root) dir="$root" ;;
      v*) name=shared ;;
    esac
    mkdir -p "$dir/src"
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n[dependencies]\n' "$name" > "$dir/pion.toml"
    echo 'pub fn value() -> Int { 1 }' > "$dir/src/lib.pion"
  done
  echo 'left = { path = "left" }' >> "$root/pion.toml"
  echo 'right = { path = "right" }' >> "$root/pion.toml"
  echo 'shared = { path = "../v61049" }' >> "$root/right/pion.toml"
  echo 'shared = { path = "../v76393" }' >> "$root/left/pion.toml"
  if msg=$("$PIONC" check "$root" 2>&1); then
    echo "FAIL: accepted colliding canonical IDs" >&2
    exit 1
  fi
  echo "$msg"
  echo "$msg" | grep -Fq "duplicate canonical package id 'shared__9b119736'"
  echo "$msg" | grep -Fq '1) path|v61049|shared (required by root -> right)'
  echo "$msg" | grep -Fq '2) path|v76393|shared (required by root -> left)'
}

# `pionc fetch --json` names the directory of every git dependency it fetched:
# also of one no code and no member uses, whole (scripts and data included),
# the same as in `packages`, and never because the cache happens to hold it.
fetch_dirs_cases() {
  fd="$TMP_DIR/fetch_dirs"
  fd_pkg() { # <dir> <name>
    mkdir -p "$1/src" "$1/scripts"
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$2" | wf > "$1/pion.toml"
    echo 'pub fn value() -> Int { 1 }' | wf > "$1/src/lib.pion"
    echo "run $2" | wf > "$1/scripts/run.txt"
  }
  fd_commit() { # <repo>
    git_fixture_init "$1" >&2
    git -C "$1" add .
    git -C "$1" -c user.name="pion-test" -c user.email="pion-test@example.com" commit -q -m init
    git -C "$1" rev-parse HEAD
  }
  # `whole` can only be a full checkout, `part` and `other` a sparse one;
  # `twin` and its subdirectory package `inner` share one commit.
  fd_pkg "$fd/whole" whole
  fd_pkg "$fd/mono/crates/part" part
  fd_pkg "$fd/mono/crates/other" other
  fd_pkg "$fd/twin" twin
  fd_pkg "$fd/twin/crates/inner" inner
  whole_rev="$(fd_commit "$fd/whole")"
  mono_rev="$(fd_commit "$fd/mono")"
  twin_rev="$(fd_commit "$fd/twin")"
  fdw="$fd/ws"
  mkdir -p "$fdw/a/src" "$fdw/b/src" "$fdw/c/src"
  wf > "$fdw/pion.toml" <<EOF
[workspace]
members = ["a", "b", "c"]

[workspace.dependencies]
inner = { git = "file://$fd/twin", rev = "$twin_rev", subdir = "crates/inner" }
other = { git = "file://$fd/mono", rev = "$mono_rev", subdir = "crates/other" }
part = { git = "file://$fd/mono", rev = "$mono_rev", subdir = "crates/part" }
twin = { git = "file://$fd/twin", rev = "$twin_rev" }
whole = { git = "file://$fd/whole", rev = "$whole_rev" }
EOF
  # `a` and `b` declare a dependency they never import, `c` has none.
  for m in a:inner b:other c:; do
    dep=${m#*:}
    m=${m%%:*}
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$m" | wf > "$fdw/$m/pion.toml"
    [ -z "$dep" ] || printf '\n[dependencies]\n%s = { workspace = true }\n' "$dep" >> "$fdw/$m/pion.toml"
    echo 'pub fn value() -> Int { 1 }' | wf > "$fdw/$m/src/lib.pion"
  done
  fd_check() { # <label> <package dir> <cache> <names that must have a dir>, then fetch options
    label=$1 dir=$2 cache=$3 want=$4
    shift 4
    PION_CACHE_DIR="$fd/$cache" "$PIONC" fetch --json "$@" "$dir" > "$fd/out.json" || {
      echo "FAIL: fetch --json ($label): $(cat "$fd/out.json")" >&2
      exit 1
    }
    python3 -S - "$label" "$want" "$fd/out.json" <<'PY'
import json, os, sys
label, want, out = sys.argv[1:4]
j = json.load(open(out))
git = {g["name"]: g for g in j["git"]}
assert sorted(git) == ["inner", "other", "part", "twin", "whole"], (label, j)
assert sorted(n for n in git if "dir" in git[n]) == want.split(), (label, j)
for n in want.split():
    d = git[n]["dir"]
    assert os.path.isabs(d), (label, n, d)
    for f in ("pion.toml", "src/lib.pion"):
        assert os.path.isfile(os.path.join(d, f)), (label, n, d, f)
    assert open(os.path.join(d, "scripts/run.txt")).read().split() == ["run", n], (label, n, d)
for p in j["packages"]:
    if p["source"] == "git":
        assert git[p["name"]]["dir"] == p["dir"], (label, p, git[p["name"]])
kind = {n: "sparse" if "/sparse/" in git[n]["dir"].replace("\\", "/") else "full" for n in want.split()}
for n in want.split():
    why = {"form": "package at the repository root"} if kind[n] == "full" else None
    assert git[n].get("full_checkout") == why, (label, n, git[n])
if label == "root, cold":
    assert kind == {"inner": "sparse", "other": "sparse", "part": "sparse", "twin": "full", "whole": "full"}, kind
PY
  }
  all="inner other part twin whole"
  fd_check "root, cold" "$fdw" cache1 "$all"
  fd_check "root, warm" "$fdw" cache1 "$all" --locked --offline
  fd_check "member, everything cached" "$fdw/a" cache1 "inner" --locked --offline
  fd_check "member, cold" "$fdw/a" cache2 "inner"
  fd_check "member without git dependencies, empty cache" "$fdw/c" cache3 "" --locked --offline
  for d in "$fdw" "$fdw/a"; do
    rc=0
    msg=$(PION_CACHE_DIR="$fd/cache4" "$PIONC" fetch --locked --offline --json "$d" 2>&1) || rc=$?
    case "$rc:$msg" in
      '1:{"ok":false,'*"is unavailable in local mirrors"*) ;;
      *) echo "FAIL: fetch --locked --offline with an empty cache in $d: rc=$rc $msg" >&2; exit 1 ;;
    esac
  done
  # Members that pin one package at two commits: `a` reaches `q` at v1 only
  # through `p`, the lock has it because of `b`. No member uses `r`.
  fd_pkg "$fd/pq/p" p
  fd_pkg "$fd/pq/q" q
  fd_pkg "$fd/pq/r" r
  printf '\n[dependencies]\nq = { path = "../q" }\n' >> "$fd/pq/p/pion.toml"
  fd_commit "$fd/pq" > /dev/null
  git -C "$fd/pq" tag v1
  echo 'v2' > "$fd/pq/q/scripts/run.txt"
  git -C "$fd/pq" -c user.name="pion-test" -c user.email="pion-test@example.com" commit -q -am v2
  git -C "$fd/pq" tag v2
  fdv="$fd/ws2"
  mkdir -p "$fdv"
  printf '[workspace]\nmembers = ["a", "b", "c"]\n\n[workspace.dependencies]\nr = { git = "file://%s", tag = "v2", subdir = "r" }\n' "$fd/pq" > "$fdv/pion.toml"
  for m in a:p:v1 b:q:v1 c:q:v2; do
    dep=${m#*:}
    m=${m%%:*}
    mkdir -p "$fdv/$m/src"
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\n%s = { git = "file://%s", tag = "%s", subdir = "%s" }\n' \
      "$m" "${dep%:*}" "$fd/pq" "${dep#*:}" "${dep%:*}" | wf > "$fdv/$m/pion.toml"
    echo 'pub fn value() -> Int { 1 }' | wf > "$fdv/$m/src/lib.pion"
  done
  for d in "$fdv" "$fdv/a"; do
    PION_CACHE_DIR="$fd/cache5" "$PIONC" fetch --json "$d" > "$fd/out.json" || {
      echo "FAIL: fetch --json with two versions of one package in $d: $(cat "$fd/out.json")" >&2
      exit 1
    }
    python3 -S - "$d" "$fd/out.json" "$fdv" <<'PY'
import json, os, sys
d, out, root = sys.argv[1:4]
j = json.load(open(out))
dirs = {(g["name"], g["ref"].split("=")[-1].split(":")[-1]): g.get("dir") for g in j["git"]}
assert sorted(dirs) == [("p", "v1"), ("q", "v1"), ("q", "v2"), ("r", "v2")], j
for only_root in ("q", "r"):
    assert (dirs[only_root, "v2"] is None) == (d != root), (d, dirs)
for (name, tag), where in dirs.items():
    if where:
        want = ["v2"] if (name, tag) == ("q", "v2") else ["run", name]
        assert open(os.path.join(where, "scripts/run.txt")).read().split() == want, (d, name, tag, where)
        assert name == "r" or any(p["dir"] == where for p in j["packages"]), (d, name, tag, j)
assert dirs["p", "v1"] and dirs["q", "v1"], (d, dirs)
PY
  done
}

p32b_half_a() {
  fetch_dirs_cases
  canonical_collision
  workspace_cases
  parallel_checks
}

p32b_half_b() {
  r3_native_size_cases
  default_members_cases
}

e2e_pair p32b_half_a p32b_half_b
echo "p32b_workspace: ALL PASSED (fetch, fetch --json dirs, check, parallel check DAG/filters/coalescing/fix, fmt, test, query, doc, build -p, run -p, auto-main, sub-pkg discovery, default-members/--workspace, negative check)"
