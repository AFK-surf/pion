#!/bin/sh
set -eu
. "$(dirname -- "$0")/../lib.sh"

# Wave J4b E2E: Cargo-style dependency aliases (`package = "..."`), canonical
# package ID (`canon_id`) symbol/CAS isolation, `pion.lock` v1 compatibility &
# `--locked`/`--offline`, package-name mismatch guard, and `E_DUPLICATE_C_SYMBOL`
# (Native + Wasm32).

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc_linux}"

BASE_TMP="$(mktemp -d)"
TMP_DIR="$BASE_TMP"
trap 'rm -rf "$BASE_TMP"' EXIT

CAS_DIR="$TMP_DIR/cas"
mkdir -p "$CAS_DIR"
e2e_seed_ccver "$CAS_DIR"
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
    if [ -n "${WASM_BATCH_TSV:-}" ]; then
      printf '%s\t%s\t%s\n' "$label" "$out_wasm" "$expected" >> "$WASM_BATCH_TSV"
    else
      wgot="$(node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$out_wasm")"
      if [ "$wgot" != "$expected" ]; then
        echo "FAIL: $label (wasm32) expected '$expected', got '$wgot'" >&2
        exit 1
      fi
    fi
  fi
}

flush_wasm_batch() {
  if [ "$HAVE_NODE" -eq 1 ] && [ -n "${WASM_BATCH_TSV:-}" ] && [ -s "$WASM_BATCH_TSV" ]; then
    python3 -S - "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$WASM_BATCH_TSV" <<'PYEOF'
import json, subprocess, sys
rt, tsv = sys.argv[1], sys.argv[2]
rows = [line.rstrip("\n").split("\t", 2) for line in open(tsv, encoding="utf-8") if line.strip()]
tok = "WAVE_J4B_WASM"
stdin = "".join(json.dumps({"wasm": wasm, "args": []}) + "\n" for _, wasm, _ in rows)
r = subprocess.run(["node", rt, "--pion-run-batch", tok], input=stdin, capture_output=True, text=True)
assert r.returncode == 0, f"wave_j4b wasm batch failed rc={r.returncode}: {r.stderr}"
receipts = {}
for line in r.stdout.splitlines():
    parts = line.split("\t", 3)
    if len(parts) == 4 and parts[0] == tok:
        receipts[int(parts[1])] = (int(parts[2]), parts[3])
assert len(receipts) == len(rows), (len(receipts), len(rows))
for i, (label, wasm, expected) in enumerate(rows):
    rc, chunks_s = receipts[i]
    out_b = bytearray()
    err_lines = []
    if chunks_s:
        for ch in chunks_s.split(","):
            if ch.startswith("o"):
                out_b.extend(bytes.fromhex(ch[1:]))
            elif ch.startswith("e"):
                err_lines.append(bytes.fromhex(ch[1:]).decode("utf-8", "replace"))
    wgot = bytes(out_b).decode("utf-8", "replace").rstrip("\r\n")
    if rc != 0 or wgot != expected:
        sys.exit(f"FAIL: {label} (wasm32) rc={rc} expected '{expected}', got '{wgot}' err={err_lines!r}")
PYEOF
    : > "$WASM_BATCH_TSV"
  fi
}


usable_cpus() {
  if [ "$(uname -s)" = Darwin ]; then
    _n=$(/usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null || echo 1)
  else
    _n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
  fi
  if [ -r /sys/fs/cgroup/cpu.max ]; then
    _cg=$(awk 'NR==1 && $1 != "max" && $2 > 0 { q=int($1/$2); if (q<1) q=1; print q }' /sys/fs/cgroup/cpu.max 2>/dev/null || true)
    if [ -n "$_cg" ] && [ "$_cg" -lt "$_n" ] 2>/dev/null; then _n="$_cg"; fi
  fi
  case "$_n" in ""|*[!0-9]*) _n=1 ;; esac
  [ "$_n" -ge 1 ] || _n=1
  printf '%s\n' "$_n"
}

run_groups() {
  _rg_cpus=$(usable_cpus)
  _rg_rc=0
  if [ "$_rg_cpus" -lt 2 ]; then
    for _rg_fn in "$@"; do
      (
        TMP_DIR="$BASE_TMP/g_$_rg_fn"
        mkdir -p "$TMP_DIR"
        "$_rg_fn"
      ) || _rg_rc=1
    done
    return "$_rg_rc"
  fi
  _rg_max=4
  [ "$_rg_cpus" -lt 4 ] && _rg_max=2
  _rg_pids=""
  _rg_n=0
  for _rg_fn in "$@"; do
    _rg_dir="$BASE_TMP/g_$_rg_fn"
    _rg_log="$BASE_TMP/g_$_rg_fn.log"
    mkdir -p "$_rg_dir"
    (
      TMP_DIR="$_rg_dir"
      "$_rg_fn"
    ) > "$_rg_log" 2>&1 &
    _rg_pids="$_rg_pids $!"
    _rg_n=$((_rg_n + 1))
    if [ "$_rg_n" -ge "$_rg_max" ]; then
      for _rg_p in $_rg_pids; do
        wait "$_rg_p" || _rg_rc=1
      done
      _rg_pids=""
      _rg_n=0
    fi
  done
  for _rg_p in $_rg_pids; do
    wait "$_rg_p" || _rg_rc=1
  done
  for _rg_fn in "$@"; do
    cat "$BASE_TMP/g_$_rg_fn.log"
  done
  return "$_rg_rc"
}

monorepo_cases() {
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
  e2e_seed_ccver "$CAS_DIR"
  export PION_CACHE_DIR="$CAS_DIR"
  WASM_BATCH_TSV="$TMP_DIR/wb.tsv"
  : > "$WASM_BATCH_TSV"
# 21. Monorepo diamond-dep root_pins convergence (workspace root + explicit member +
#     cold symlinked PION_CACHE_DIR + aliased local dep isolation) and split-identity
#     E_TYPE_MISMATCH source-listing fixit across check/build/test.
MONO_WORK="$TMP_DIR/mono_work"
MONO_GIT="$TMP_DIR/mono_pkgs.git"
mkdir -p "$MONO_WORK/packages/proxy/src" "$MONO_WORK/packages/shadowsocks/src"
wf > "$MONO_WORK/packages/proxy/pion.toml" <<'EOF'
[package]
name = "proxy"
version = "0.1.0"
EOF
wf > "$MONO_WORK/packages/proxy/src/lib.pion" <<'EOF'
pub struct Addr {
  pub port : Int
}

pub fn make_addr(p : Int) -> Addr {
  Addr::{ port: p }
}

pub fn addr_tag() -> Int { 10 }
EOF
wf > "$MONO_WORK/packages/shadowsocks/pion.toml" <<'EOF'
[package]
name = "shadowsocks"
version = "0.1.0"

[dependencies]
proxy = { path = "../proxy" }
EOF
wf > "$MONO_WORK/packages/shadowsocks/src/lib.pion" <<'EOF'
import "proxy"

pub fn wrap(a : proxy::Addr) -> Int {
  a.port + proxy::addr_tag()
}

pub fn ss_tag() -> Int {
  proxy::addr_tag()
}
EOF
git_fixture_init "$MONO_WORK"
git -C "$MONO_WORK" add .
git -C "$MONO_WORK" -c user.email="test@example.com" -c user.name="Test" commit -q -m "initial proxy v0.1.0 + shadowsocks v0.1.0"
git -C "$MONO_WORK" tag proxy-v0.1.0
git -C "$MONO_WORK" tag ss-v0.1.0
REV_SS="$(git -C "$MONO_WORK" rev-parse HEAD)"

wf > "$MONO_WORK/packages/proxy/src/lib.pion" <<'EOF'
pub struct Addr {
  pub port : Int
}

pub fn make_addr(p : Int) -> Addr {
  Addr::{ port: p }
}

pub fn addr_tag() -> Int { 20 }
EOF
git -C "$MONO_WORK" add packages/proxy/src/lib.pion
git -C "$MONO_WORK" -c user.email="test@example.com" -c user.name="Test" commit -q -m "proxy v0.1.1"
git -C "$MONO_WORK" tag proxy-v0.1.1
REV_P1="$(git -C "$MONO_WORK" rev-parse HEAD)"

wf > "$MONO_WORK/packages/proxy/src/lib.pion" <<'EOF'
pub struct Addr {
  pub port : Int
}

pub fn make_addr(p : Int) -> Addr {
  Addr::{ port: p }
}

pub fn addr_tag() -> Int { 30 }
EOF
git -C "$MONO_WORK" add packages/proxy/src/lib.pion
git -C "$MONO_WORK" -c user.email="test@example.com" -c user.name="Test" commit -q -m "proxy v0.1.2"
git -C "$MONO_WORK" tag proxy-v0.1.2
REV_P2="$(git -C "$MONO_WORK" rev-parse HEAD)"

git clone -q --bare "$MONO_WORK" "$MONO_GIT"
REV_SS_12="$(printf '%s' "$REV_SS" | cut -c1-12)"
REV_P1_12="$(printf '%s' "$REV_P1" | cut -c1-12)"
REV_P2_12="$(printf '%s' "$REV_P2" | cut -c1-12)"

# 21a. Workspace without [workspace.dependencies]: member A pins proxy-v0.1.1,
#      member B depends on A (path) + shadowsocks@ss-v0.1.0 (which has path = "../proxy").
WS_TERN="$TMP_DIR/ws_tern"
mkdir -p "$WS_TERN/packages/tern_proxy/src" "$WS_TERN/packages/tern_daemon/src"
wf > "$WS_TERN/pion.toml" <<'EOF'
[workspace]
members = ["packages/tern_proxy", "packages/tern_daemon"]
EOF
wf > "$WS_TERN/packages/tern_proxy/pion.toml" <<EOF
[package]
name = "tern_proxy"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.1", subdir = "packages/proxy" }
EOF
wf > "$WS_TERN/packages/tern_proxy/src/lib.pion" <<'EOF'
import "proxy"

pub fn mk(p : Int) -> proxy::Addr {
  proxy::make_addr(p)
}
EOF
wf > "$WS_TERN/packages/tern_daemon/pion.toml" <<EOF
[package]
name = "tern_daemon"
version = "0.1.0"

[dependencies]
tern_proxy = { path = "../tern_proxy" }
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
EOF
wf > "$WS_TERN/packages/tern_daemon/src/main.pion" <<'EOF'
import "tern_proxy"
import "shadowsocks"

pub fn run_val() -> Int {
  shadowsocks::wrap(tern_proxy::mk(7))
}

pub fn main(world : World) -> Int {
  io_println(world, "tern=" + run_val().to_string())
  0
}
EOF
wf > "$WS_TERN/packages/tern_daemon/src/daemon_test.pion" <<'EOF'
test "monorepo diamond converges to proxy-v0.1.1" {
  if run_val() != 27 {
    panic("expected 27")
  }
}
EOF

# 21b. Brand-new cold cache behind a symlinked ancestor (tests drv_git_cache_root ancestor canon)
mkdir -p "$TMP_DIR/sym_cas_real"
ln -s "$TMP_DIR/sym_cas_real" "$TMP_DIR/sym_cas_link"
COLD_SYM_CAS="$TMP_DIR/sym_cas_link/fresh_cold_cas"
e2e_seed_ccver "$COLD_SYM_CAS"
PION_CACHE_DIR="$COLD_SYM_CAS" "$PIONC" check --json "$WS_TERN" | grep -q '"ok":true'
PION_CACHE_DIR="$COLD_SYM_CAS" "$PIONC" test "$WS_TERN" >/dev/null
PION_CACHE_DIR="$COLD_SYM_CAS" "$PIONC" test "$WS_TERN/packages/tern_daemon" >/dev/null
run_native_and_wasm "$WS_TERN/packages/tern_daemon" "tern=27" "tern_monorepo_diamond"

# 21c. Conflicting member pins (proxy-v0.1.1 vs proxy-v0.1.2) -> fail-closed split,
#      and E_TYPE_MISMATCH fixit lists both conflicting git sources without raw canon_id hash.
WS_SPLIT="$TMP_DIR/ws_split"
mkdir -p "$WS_SPLIT/packages/member_a/src" "$WS_SPLIT/packages/member_b/src" "$WS_SPLIT/packages/app/src"
wf > "$WS_SPLIT/pion.toml" <<'EOF'
[workspace]
members = ["packages/member_a", "packages/member_b", "packages/app"]
EOF
wf > "$WS_SPLIT/packages/member_a/pion.toml" <<EOF
[package]
name = "member_a"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.1", subdir = "packages/proxy" }
EOF
wf > "$WS_SPLIT/packages/member_a/src/lib.pion" <<'EOF'
import "proxy"
pub fn mk_a(p : Int) -> proxy::Addr { proxy::make_addr(p) }
EOF
wf > "$WS_SPLIT/packages/member_b/pion.toml" <<EOF
[package]
name = "member_b"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.2", subdir = "packages/proxy" }
EOF
wf > "$WS_SPLIT/packages/member_b/src/lib.pion" <<'EOF'
import "proxy"
pub fn tag_b() -> Int { proxy::addr_tag() }
EOF
wf > "$WS_SPLIT/packages/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
member_a = { path = "../member_a" }
member_b = { path = "../member_b" }
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
EOF
wf > "$WS_SPLIT/packages/app/src/main.pion" <<'EOF'
import "member_a"
import "member_b"
import "shadowsocks"

pub fn main() -> Int {
  shadowsocks::wrap(member_a::mk_a(7)) + member_b::tag_b()
}
EOF

check_split_diag() {
  local label="$1"
  local out="$2"
  local rc="$3"
  if [ "$rc" -eq 0 ] || ! printf '%s' "$out" | grep -q '"E_TYPE_MISMATCH"'; then
    echo "FAIL ($label): expected E_TYPE_MISMATCH, rc=$rc out=$out" >&2
    exit 1
  fi
  if ! printf '%s' "$out" | grep -q 'package `proxy` is loaded from multiple sources' || \
     ! printf '%s' "$out" | grep -q "@$REV_P1_12 (subdir packages/proxy)" || \
     ! printf '%s' "$out" | grep -q "@$REV_SS_12 (subdir packages/proxy)" || \
     ! printf '%s' "$out" | grep -q "@$REV_P2_12 (subdir packages/proxy)"; then
    echo "FAIL ($label): split-identity fixit missing conflicting git sources! out=$out" >&2
    exit 1
  fi
}

set +e
SP_CHK_OUT="$("$PIONC" check --json "$WS_SPLIT" 2>&1)"
SP_CHK_RC=$?
SP_TST_OUT="$("$PIONC" test --json "$WS_SPLIT" 2>&1)"
SP_TST_RC=$?
SP_BLD_OUT="$("$PIONC" build -o "$TMP_DIR/ws_split_bin" "$WS_SPLIT/packages/app" 2>&1)"
SP_BLD_RC=$?
set -e
check_split_diag "check" "$SP_CHK_OUT" "$SP_CHK_RC"
check_split_diag "test" "$SP_TST_OUT" "$SP_TST_RC"
check_split_diag "build" "$SP_BLD_OUT" "$SP_BLD_RC"

# 21c-2. Split-identity diagnostic filter:
#   (a) Unrelated E_TYPE_MISMATCH mentioning a split package name only on one
#       side (`Int` vs `json::Tag`) or on both sides with the SAME canonical ID
#       (`json::Tag` vs `json::Other`) must NOT emit `loaded from multiple sources`.
#   (b) Distinct git repositories with the same package name (`json`) colliding
#       across expected/found MUST emit `loaded from multiple sources` with
#       cross-repo wording ("different repositories") instead of falsely advising
#       "align their git rev/tag".
#   (c) Root-package self-collision (`Addr` vs `proxy__<8hex>::Addr`) MUST still
#       emit `loaded from multiple sources`.
SPLIT_FILT="$TMP_DIR/split_diag_filter"
mkdir -p "$SPLIT_FILT/a/json/src" "$SPLIT_FILT/b/json/src" "$SPLIT_FILT/mid/src" "$SPLIT_FILT/app_unrel/src" "$SPLIT_FILT/app_same/src"
wf > "$SPLIT_FILT/a/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
wf > "$SPLIT_FILT/a/json/src/lib.pion" <<'EOF'
pub struct Tag { x : Int }
pub struct Other { y : Int }
pub fn mk() -> Tag { Tag::{ x: 1 } }
pub fn mk_other() -> Other { Other::{ y: 2 } }
EOF
wf > "$SPLIT_FILT/b/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
wf > "$SPLIT_FILT/b/json/src/lib.pion" <<'EOF'
pub struct Tag { x : Int }
pub fn mk() -> Tag { Tag::{ x: 9 } }
EOF
wf > "$SPLIT_FILT/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"
[dependencies]
json = { path = "../b/json" }
EOF
wf > "$SPLIT_FILT/mid/src/lib.pion" <<'EOF'
import "json"
pub fn mid_val() -> Int { json::mk().x }
EOF
wf > "$SPLIT_FILT/app_unrel/pion.toml" <<'EOF'
[package]
name = "app_unrel"
version = "0.1.0"
[dependencies]
json = { path = "../a/json" }
mid = { path = "../mid" }
EOF
wf > "$SPLIT_FILT/app_unrel/src/main.pion" <<'EOF'
import "json"
import "mid"
pub fn main() -> Int {
  let _ = mid::mid_val()
  let _ : Int = json::mk()
  0
}
EOF
wf > "$SPLIT_FILT/app_same/pion.toml" <<'EOF'
[package]
name = "app_same"
version = "0.1.0"
[dependencies]
json = { path = "../a/json" }
mid = { path = "../mid" }
EOF
wf > "$SPLIT_FILT/app_same/src/main.pion" <<'EOF'
import "json"
import "mid"
pub fn main() -> Int {
  let _ = mid::mid_val()
  let _ : json::Tag = json::mk_other()
  0
}
EOF
for SF_APP in "$SPLIT_FILT/app_unrel" "$SPLIT_FILT/app_same"; do
  set +e
  SF_OUT="$("$PIONC" check --json "$SF_APP" 2>&1)"
  SF_RC=$?
  set -e
  if [ "$SF_RC" -eq 0 ] || ! printf '%s' "$SF_OUT" | grep -q '"E_TYPE_MISMATCH"'; then
    echo "FAIL (split_diag_filter $(basename "$SF_APP")): expected E_TYPE_MISMATCH, rc=$SF_RC out=$SF_OUT" >&2
    exit 1
  fi
  if printf '%s' "$SF_OUT" | grep -q 'loaded from multiple sources'; then
    echo "FAIL (split_diag_filter $(basename "$SF_APP")): unexpected false-positive split note! out=$SF_OUT" >&2
    exit 1
  fi
done

# The two distinct leaf types reach app only through their respective parents.
for side in a b; do
  mkdir -p "$SPLIT_FILT/$side/leaf/src" "$SPLIT_FILT/mid_$side/src"
  wf > "$SPLIT_FILT/$side/leaf/pion.toml" <<'EOF'
[package]
name = "leaf"
version = "0.1.0"
EOF
  wf > "$SPLIT_FILT/$side/leaf/src/lib.pion" <<'EOF'
pub struct Tag { x : Int }
pub fn mk() -> Tag { Tag::{ x: 1 } }
EOF
  wf > "$SPLIT_FILT/mid_$side/pion.toml" <<EOF
[package]
name = "mid_$side"
version = "0.1.0"
[dependencies]
leaf = { path = "../$side/leaf" }
EOF
  wf > "$SPLIT_FILT/mid_$side/src/lib.pion" <<'EOF'
import "leaf"
pub fn mk() -> leaf::Tag { leaf::mk() }
pub fn read(t : leaf::Tag) -> Int { t.x }
EOF
done
mkdir -p "$SPLIT_FILT/app/src"
wf > "$SPLIT_FILT/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
[dependencies]
mid_a = { path = "../mid_a" }
mid_b = { path = "../mid_b" }
EOF
wf > "$SPLIT_FILT/app/src/main.pion" <<'EOF'
import "mid_a"
import "mid_b"
pub fn main() -> Int { mid_a::read(mid_b::mk()) }
EOF
if chains=$("$PIONC" check --json "$SPLIT_FILT/app" 2>&1) ||
   ! printf '%s' "$chains" | grep -q 'package `leaf` is loaded from multiple sources' ||
   ! printf '%s' "$chains" | grep -q '/a/leaf via app -> mid_a;' ||
   ! printf '%s' "$chains" | grep -q '/b/leaf via app -> mid_b)'; then
  echo "FAIL (split parent chains): $chains" >&2
  exit 1
fi

# (b) Cross-repo distinct git repos colliding on expected/found:
XREPO_A="$TMP_DIR/xrepo_json_a.git"
XREPO_B="$TMP_DIR/xrepo_json_b.git"
for XR in "$XREPO_A" "$XREPO_B"; do
  mkdir -p "$XR/json/src"
  wf > "$XR/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
  wf > "$XR/json/src/lib.pion" <<'EOF'
pub struct Tag { x : Int }
pub fn mk() -> Tag { Tag::{ x: 1 } }
EOF
  git_fixture_init "$XR"
  git -C "$XR" add .
  git -C "$XR" -c user.email="test@example.com" -c user.name="test" commit -q -m "init"
done
REV_XA="$(git -C "$XREPO_A" rev-parse HEAD)"
REV_XB="$(git -C "$XREPO_B" rev-parse HEAD)"
mkdir -p "$SPLIT_FILT/xmid/src" "$SPLIT_FILT/xapp/src"
wf > "$SPLIT_FILT/xmid/pion.toml" <<EOF
[package]
name = "xmid"
version = "0.1.0"
[dependencies]
json = { git = "file://$XREPO_B", rev = "$REV_XB", subdir = "json" }
EOF
wf > "$SPLIT_FILT/xmid/src/lib.pion" <<'EOF'
import "json"
pub fn mk_b() -> json::Tag { json::mk() }
EOF
wf > "$SPLIT_FILT/xapp/pion.toml" <<EOF
[package]
name = "xapp"
version = "0.1.0"
[dependencies]
json = { git = "file://$XREPO_A", rev = "$REV_XA", subdir = "json" }
xmid = { path = "../xmid" }
EOF
wf > "$SPLIT_FILT/xapp/src/main.pion" <<'EOF'
import "json"
import "xmid"
pub fn main() -> Int {
  let _ : json::Tag = xmid::mk_b()
  0
}
EOF
set +e
XREPO_OUT="$("$PIONC" check --json "$SPLIT_FILT/xapp" 2>&1)"
XREPO_RC=$?
set -e
if [ "$XREPO_RC" -eq 0 ] || ! printf '%s' "$XREPO_OUT" | grep -q '"E_TYPE_MISMATCH"'; then
  echo "FAIL (split_diag_filter xrepo): expected E_TYPE_MISMATCH, rc=$XREPO_RC out=$XREPO_OUT" >&2
  exit 1
fi
if ! printf '%s' "$XREPO_OUT" | grep -q 'package `json` is loaded from multiple sources' || \
   ! printf '%s' "$XREPO_OUT" | grep -q 'different repositories'; then
  echo "FAIL (split_diag_filter xrepo): expected cross-repo split note! out=$XREPO_OUT" >&2
  exit 1
fi
if printf '%s' "$XREPO_OUT" | grep -q 'align their git rev/tag'; then
  echo "FAIL (split_diag_filter xrepo): must not advise aligning git rev/tag across distinct repos! out=$XREPO_OUT" >&2
  exit 1
fi

# (c) Root-package self-collision (`Addr` vs `proxy::Addr`, plus path-only wording):
mkdir -p "$SPLIT_FILT/self_other/src" "$SPLIT_FILT/self_mid/src" "$SPLIT_FILT/self_root/src"
wf > "$SPLIT_FILT/self_other/pion.toml" <<'EOF'
[package]
name = "proxy"
version = "0.1.0"
EOF
wf > "$SPLIT_FILT/self_other/src/lib.pion" <<'EOF'
pub struct Addr { port : Int }
pub fn mk() -> Addr { Addr::{ port: 80 } }
EOF
wf > "$SPLIT_FILT/self_mid/pion.toml" <<'EOF'
[package]
name = "self_mid"
version = "0.1.0"
[dependencies]
proxy = { path = "../self_other" }
EOF
wf > "$SPLIT_FILT/self_mid/src/lib.pion" <<'EOF'
import "proxy"
pub fn mk_other() -> proxy::Addr { proxy::mk() }
EOF
wf > "$SPLIT_FILT/self_root/pion.toml" <<'EOF'
[package]
name = "proxy"
version = "0.1.0"
[dependencies]
self_mid = { path = "../self_mid" }
EOF
wf > "$SPLIT_FILT/self_root/src/main.pion" <<'EOF'
import "self_mid"
pub struct Addr { port : Int }
pub fn main() -> Int {
  let _ : Addr = self_mid::mk_other()
  0
}
EOF
set +e
SELF_OUT="$("$PIONC" check --json "$SPLIT_FILT/self_root" 2>&1)"
SELF_RC=$?
set -e
if [ "$SELF_RC" -eq 0 ] || ! printf '%s' "$SELF_OUT" | grep -q '"E_TYPE_MISMATCH"' || \
   ! printf '%s' "$SELF_OUT" | grep -q 'package `proxy` is loaded from multiple sources' || \
   ! printf '%s' "$SELF_OUT" | grep -q 'different paths'; then
  echo "FAIL (split_diag_filter self_root): expected root self-collision path-only split note! rc=$SELF_RC out=$SELF_OUT" >&2
  exit 1
fi
if printf '%s' "$SELF_OUT" | grep -q 'align their git rev/tag'; then
  echo "FAIL (split_diag_filter self_root): path-only split must not mention git rev/tag! out=$SELF_OUT" >&2
  exit 1
fi

# (d) Same git repository referenced via different URL spellings (`file://$XREPO_A`
#     vs `file://$XREPO_A/.git`) MUST be recognized as the SAME repo (align rev/tag),
#     NOT falsely labeled as "different repositories".
mkdir -p "$SPLIT_FILT/same_url_mid/src" "$SPLIT_FILT/same_url_app/src"
wf > "$SPLIT_FILT/same_url_mid/pion.toml" <<EOF
[package]
name = "same_url_mid"
version = "0.1.0"
[dependencies]
json = { git = "file://$XREPO_A/.git", rev = "$REV_XA", subdir = "json" }
EOF
wf > "$SPLIT_FILT/same_url_mid/src/lib.pion" <<'EOF'
import "json"
pub fn mk_alt() -> json::Tag { json::mk() }
EOF
wf > "$SPLIT_FILT/same_url_app/pion.toml" <<EOF
[package]
name = "same_url_app"
version = "0.1.0"
[dependencies]
json = { git = "file://$XREPO_A", rev = "$REV_XA", subdir = "json" }
same_url_mid = { path = "../same_url_mid" }
EOF
wf > "$SPLIT_FILT/same_url_app/src/main.pion" <<'EOF'
import "json"
import "same_url_mid"
pub fn main() -> Int {
  let _ : json::Tag = same_url_mid::mk_alt()
  0
}
EOF
set +e
SAME_URL_OUT="$("$PIONC" check --json "$SPLIT_FILT/same_url_app" 2>&1)"
SAME_URL_RC=$?
set -e
if [ "$SAME_URL_RC" -eq 0 ] || ! printf '%s' "$SAME_URL_OUT" | grep -q '"E_TYPE_MISMATCH"' || \
   ! printf '%s' "$SAME_URL_OUT" | grep -q 'package `json` is loaded from multiple sources' || \
   ! printf '%s' "$SAME_URL_OUT" | grep -q 'align their git rev/tag'; then
  echo "FAIL (split_diag_filter same_url): expected same-repo align hint! rc=$SAME_URL_RC out=$SAME_URL_OUT" >&2
  exit 1
fi
if printf '%s' "$SAME_URL_OUT" | grep -q 'different repositories'; then
  echo "FAIL (split_diag_filter same_url): same repo with /.git suffix must not say different repositories! out=$SAME_URL_OUT" >&2
  exit 1
fi

# (e) Unrelated root package (`app_local_tag != json`) with its own local `struct Tag`
#     mismatched against `json::Tag` while `json` is split in the graph must NOT emit
#     `loaded from multiple sources`.
mkdir -p "$SPLIT_FILT/app_local_tag/src"
wf > "$SPLIT_FILT/app_local_tag/pion.toml" <<'EOF'
[package]
name = "app_local_tag"
version = "0.1.0"
[dependencies]
json = { path = "../a/json" }
mid = { path = "../mid" }
EOF
wf > "$SPLIT_FILT/app_local_tag/src/main.pion" <<'EOF'
import "json"
import "mid"
struct Tag { x : Int }
pub fn main() -> Int {
  let _ = mid::mid_val()
  let _ : Tag = json::mk()
  0
}
EOF
set +e
LTAG_OUT="$("$PIONC" check --json "$SPLIT_FILT/app_local_tag" 2>&1)"
LTAG_RC=$?
set -e
if [ "$LTAG_RC" -eq 0 ] || ! printf '%s' "$LTAG_OUT" | grep -q '"E_TYPE_MISMATCH"'; then
  echo "FAIL (split_diag_filter app_local_tag): expected E_TYPE_MISMATCH, rc=$LTAG_RC out=$LTAG_OUT" >&2
  exit 1
fi
if printf '%s' "$LTAG_OUT" | grep -q 'loaded from multiple sources'; then
  echo "FAIL (split_diag_filter app_local_tag): unrelated root Tag vs json::Tag must not emit split note! out=$LTAG_OUT" >&2
  exit 1
fi

# 21d. Explicitly aliased local path dep sharing declared name "proxy" must NOT
#      clobber the unaliased root pin for "proxy".
ALIAS_PIN="$TMP_DIR/alias_pin_ws"
mkdir -p "$ALIAS_PIN/local_alt_proxy/src" "$ALIAS_PIN/app/src"
wf > "$ALIAS_PIN/local_alt_proxy/pion.toml" <<'EOF'
[package]
name = "proxy"
version = "0.1.0"
EOF
wf > "$ALIAS_PIN/local_alt_proxy/src/lib.pion" <<'EOF'
pub fn alt_val() -> Int { 99 }
EOF
wf > "$ALIAS_PIN/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.1", subdir = "packages/proxy" }
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
alt_proxy = { package = "proxy", path = "../local_alt_proxy" }
EOF
wf > "$ALIAS_PIN/app/src/main.pion" <<'EOF'
import "proxy"
import "shadowsocks"
import "alt_proxy"

pub fn main(world : World) -> Int {
  let v = shadowsocks::wrap(proxy::make_addr(5)) + alt_proxy::alt_val()
  io_println(world, "alias_pin=" + v.to_string())
  0
}
EOF
run_native_and_wasm "$ALIAS_PIN/app" "alias_pin=124" "alias_pin_isolation"

# 21e. P1-1 regression: standalone root's direct pin (Tier 2: proxy-v0.1.1) MUST beat
#      a transitive local path dep's conflicting pin (Tier 3: proxy-v0.1.2).
P1_1="$TMP_DIR/p1_1_standalone_tier"
mkdir -p "$P1_1/util/src" "$P1_1/app/src"
wf > "$P1_1/util/pion.toml" <<EOF
[package]
name = "util"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.2", subdir = "packages/proxy" }
EOF
wf > "$P1_1/util/src/lib.pion" <<'EOF'
import "proxy"
pub fn util_tag() -> Int { proxy::addr_tag() }
EOF
wf > "$P1_1/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.1", subdir = "packages/proxy" }
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
util = { path = "../util" }
EOF
wf > "$P1_1/app/src/main.pion" <<'EOF'
import "proxy"
import "shadowsocks"
import "util"

pub fn main(world : World) -> Int {
  let v = shadowsocks::wrap(proxy::make_addr(5)) + util::util_tag()
  io_println(world, "p1_1=" + v.to_string())
  0
}
EOF
run_native_and_wasm "$P1_1/app" "p1_1=55" "p1_1_tier2_beats_tier3"

# 21f. Local workspace member MUST NOT silently hijack an external git repo's internal
#      relative `../<dep>` sibling (even when the local member has the same package name
#      and an incompatible API), AND `[workspace.dependencies]` Tier-1 git pin beats
#      Tier-2 member git pin for the same git repo.
P1_2="$TMP_DIR/p1_2_local_no_hijack"
mkdir -p "$P1_2/proxy/src" "$P1_2/app/src"
wf > "$P1_2/pion.toml" <<'EOF'
[workspace]
members = ["proxy", "app"]
EOF
wf > "$P1_2/proxy/pion.toml" <<'EOF'
[package]
name = "proxy"
version = "0.1.0"
EOF
wf > "$P1_2/proxy/src/lib.pion" <<'EOF'
pub fn local_only() -> Int { 77 }
EOF
wf > "$P1_2/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
proxy = { path = "../proxy" }
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
EOF
wf > "$P1_2/app/src/main.pion" <<'EOF'
import "proxy"
import "shadowsocks"

pub fn main(world : World) -> Int {
  let v = proxy::local_only() + shadowsocks::ss_tag()
  io_println(world, "p1_2=" + v.to_string())
  0
}
EOF
"$PIONC" check --json "$P1_2" | grep -q '"ok":true'
"$PIONC" check --json "$P1_2/app" | grep -q '"ok":true'
run_native_and_wasm "$P1_2/app" "p1_2=87" "p1_2_local_no_hijack"

# 21f2. Tier-1 `[workspace.dependencies]` same-repo git pin MUST beat Tier-2 member git pin.
P1_2T="$TMP_DIR/p1_2_tier1_git_beats_tier2"
mkdir -p "$P1_2T/app/src" "$P1_2T/other/src"
wf > "$P1_2T/pion.toml" <<EOF
[workspace]
members = ["app", "other"]

[workspace.dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.1", subdir = "packages/proxy" }
EOF
wf > "$P1_2T/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
proxy = { workspace = true }
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
EOF
wf > "$P1_2T/app/src/main.pion" <<'EOF'
import "proxy"
import "shadowsocks"

pub fn main(world : World) -> Int {
  io_println(world, "p1_2t=" + shadowsocks::wrap(proxy::make_addr(1)).to_string())
  0
}
EOF
wf > "$P1_2T/other/pion.toml" <<EOF
[package]
name = "other"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.2", subdir = "packages/proxy" }
EOF
wf > "$P1_2T/other/src/lib.pion" <<'EOF'
import "proxy"
pub fn other_tag() -> Int { proxy::addr_tag() }
EOF
"$PIONC" check --json "$P1_2T" | grep -q '"ok":true'
"$PIONC" check --json "$P1_2T/app" | grep -q '"ok":true'
run_native_and_wasm "$P1_2T/app" "p1_2t=21" "p1_2t_tier1_git_beats_tier2"

# 21g. P1-3 regression + lazy offline safety: workspace member `a` pins proxy-v0.1.1
#      (and also has an unrelated unrequested git dep), while independent member `b`
#      depends only on shadowsocks@ss-v0.1.0. `test ws`, `test ws/packages/b`, and
#      `build ws/packages/b` MUST all resolve `b` to proxy-v0.1.1 (20), keep `pion.lock`
#      identical, and pass `--locked --offline` without fetching unrelated sibling deps.
P1_3="$TMP_DIR/p1_3_invoc_indep"
mkdir -p "$P1_3/packages/a/src" "$P1_3/packages/b/src"
wf > "$P1_3/pion.toml" <<'EOF'
[workspace]
members = ["packages/a", "packages/b"]
EOF
wf > "$P1_3/packages/a/pion.toml" <<EOF
[package]
name = "a"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "proxy-v0.1.1", subdir = "packages/proxy" }
EOF
wf > "$P1_3/packages/a/src/lib.pion" <<'EOF'
import "proxy"
pub fn a_tag() -> Int { proxy::addr_tag() }
EOF
wf > "$P1_3/packages/b/pion.toml" <<EOF
[package]
name = "b"
version = "0.1.0"

[dependencies]
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
EOF
wf > "$P1_3/packages/b/src/main.pion" <<'EOF'
import "shadowsocks"

pub fn main(world : World) -> Int {
  io_println(world, "p1_3=" + shadowsocks::ss_tag().to_string())
  0
}
EOF
wf > "$P1_3/packages/b/src/b_test.pion" <<'EOF'
import "shadowsocks"

test "independent member resolves same Tier-2 pin from root and member" {
  if shadowsocks::ss_tag() != 20 {
    panic("expected 20")
  }
}
EOF
"$PIONC" test "$P1_3" >/dev/null
P1_3_LOCK_BEFORE="$(cat "$P1_3/pion.lock")"
"$PIONC" test --locked --offline "$P1_3/packages/b" >/dev/null
run_native_and_wasm "$P1_3/packages/b" "p1_3=20" "p1_3_invoc_indep"
if [ "$(cat "$P1_3/pion.lock")" != "$P1_3_LOCK_BEFORE" ]; then
  echo "FAIL: p1_3 pion.lock drifted between ws root and member invocation!" >&2
  exit 1
fi
# Lazy Tier-2 safety: adding an unrelated unreachable git dep on member `a` must NOT
# break `pionc build/test --locked --offline` on independent member `b` (which never asks for it).
wf >> "$P1_3/packages/a/pion.toml" <<'EOF'
unrelated_unreachable = { git = "file:///nonexistent/pion-lazy-pin-guard.git", tag = "v0" }
EOF
"$PIONC" test --locked --offline "$P1_3/packages/b" >/dev/null

# 21h. Distinct git URL isolation: a pin from a DIFFERENT git URL (`MONO_GIT_MIRROR`)
#      MUST NEVER hijack `MONO_GIT/shadowsocks` (stays 10 when no `MONO_GIT` pin exists),
#      and MUST NOT poison `MONO_GIT` convergence when a same-URL pin (`m1`) also exists (20).
MONO_GIT_MIRROR="$TMP_DIR/mono_pkgs_mirror.git"
git clone -q --bare "$MONO_WORK" "$MONO_GIT_MIRROR"
P2_C0="$TMP_DIR/p2_c_mirror_no_hijack"
mkdir -p "$P2_C0/packages/m2/src" "$P2_C0/packages/b/src"
wf > "$P2_C0/pion.toml" <<'EOF'
[workspace]
members = ["packages/m2", "packages/b"]
EOF
wf > "$P2_C0/packages/m2/pion.toml" <<EOF
[package]
name = "m2"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT_MIRROR", rev = "$REV_P1", subdir = "packages/proxy" }
EOF
wf > "$P2_C0/packages/m2/src/lib.pion" <<'EOF'
import "proxy"
pub fn t2() -> Int { proxy::addr_tag() }
EOF
wf > "$P2_C0/packages/b/pion.toml" <<EOF
[package]
name = "b"
version = "0.1.0"

[dependencies]
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
EOF
wf > "$P2_C0/packages/b/src/main.pion" <<'EOF'
import "shadowsocks"

pub fn main(world : World) -> Int {
  io_println(world, "p2_c0=" + shadowsocks::ss_tag().to_string())
  0
}
EOF
"$PIONC" test "$P2_C0" >/dev/null
run_native_and_wasm "$P2_C0/packages/b" "p2_c0=10" "p2_c_mirror_no_hijack"

P2_C="$TMP_DIR/p2_c_distinct_url_same_repo_converge"
mkdir -p "$P2_C/packages/m1/src" "$P2_C/packages/m2/src" "$P2_C/packages/b/src"
wf > "$P2_C/pion.toml" <<'EOF'
[workspace]
members = ["packages/m1", "packages/m2", "packages/b"]
EOF
wf > "$P2_C/packages/m1/pion.toml" <<EOF
[package]
name = "m1"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", rev = "$REV_P1", subdir = "packages/proxy" }
EOF
wf > "$P2_C/packages/m1/src/lib.pion" <<'EOF'
import "proxy"
pub fn t1() -> Int { proxy::addr_tag() }
EOF
wf > "$P2_C/packages/m2/pion.toml" <<EOF
[package]
name = "m2"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT_MIRROR", rev = "$REV_P1", subdir = "packages/proxy" }
EOF
wf > "$P2_C/packages/m2/src/lib.pion" <<'EOF'
import "proxy"
pub fn t2() -> Int { proxy::addr_tag() }
EOF
wf > "$P2_C/packages/b/pion.toml" <<EOF
[package]
name = "b"
version = "0.1.0"

[dependencies]
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
EOF
wf > "$P2_C/packages/b/src/main.pion" <<'EOF'
import "shadowsocks"

pub fn main(world : World) -> Int {
  io_println(world, "p2_c=" + shadowsocks::ss_tag().to_string())
  0
}
EOF
wf > "$P2_C/packages/b/src/b_test.pion" <<'EOF'
import "shadowsocks"

test "same-repo URL pin converges without interference from mirror URL" {
  if shadowsocks::ss_tag() != 20 {
    panic("expected 20")
  }
}
EOF
"$PIONC" test "$P2_C" >/dev/null
"$PIONC" test "$P2_C/packages/b" >/dev/null
run_native_and_wasm "$P2_C/packages/b" "p2_c=20" "p2_c_distinct_url_isolated"

# 21i. Cross-repo same-name isolation (Patrol Round 1400: `invar/pixels -> ../zip` +
#      unaliased `[workspace.dependencies] zip` from `pion-packages` MUST NOT hijack `invar/zip`,
#      while `pion-packages/tar -> ../zip` STILL converges onto `pion-packages/zip@v2`).
REPO_A_WORK="$TMP_DIR/repo_a_work"
REPO_A_GIT="$TMP_DIR/repo_a.git"
mkdir -p "$REPO_A_WORK/packages/zip/src" "$REPO_A_WORK/packages/pixels/src" "$REPO_A_WORK/vendor/zip/src"
wf > "$REPO_A_WORK/packages/zip/pion.toml" <<'EOF'
[package]
name = "zip"
version = "0.1.0"
EOF
wf > "$REPO_A_WORK/packages/zip/src/lib.pion" <<'EOF'
pub struct ZipTok {
  pub v : Int
}
pub fn mk_tok() -> ZipTok { ZipTok::{ v: 101 } }
pub fn invar_deflate() -> Int { 101 }
EOF
wf > "$REPO_A_WORK/vendor/zip/pion.toml" <<'EOF'
[package]
name = "zip"
version = "0.1.0"
EOF
wf > "$REPO_A_WORK/vendor/zip/src/lib.pion" <<'EOF'
pub fn invar_deflate() -> Int { 999 }
pub fn vendor_zip_id() -> Int { 999 }
EOF
wf > "$REPO_A_WORK/packages/pixels/pion.toml" <<'EOF'
[package]
name = "pixels"
version = "0.1.0"

[dependencies]
zip = { path = "../zip" }
EOF
wf > "$REPO_A_WORK/packages/pixels/src/lib.pion" <<'EOF'
import "zip"
pub fn decode_png() -> Int { zip::invar_deflate() }
pub fn read_tok(t : zip::ZipTok) -> Int { t.v }
EOF
git_fixture_init "$REPO_A_WORK"
git -C "$REPO_A_WORK" add .
git -C "$REPO_A_WORK" -c user.email="test@example.com" -c user.name="Test" commit -q -m "repoA v1"
git -C "$REPO_A_WORK" tag invar-v1
wf > "$REPO_A_WORK/packages/zip/src/lib.pion" <<'EOF'
pub struct ZipTok {
  pub v : Int
}
pub fn mk_tok() -> ZipTok { ZipTok::{ v: 102 } }
pub fn invar_deflate() -> Int { 102 }
EOF
git -C "$REPO_A_WORK" -c user.email="test@example.com" -c user.name="Test" commit -qam "repoA zip v2"
git -C "$REPO_A_WORK" tag invar-zip-v2
git clone -q --bare "$REPO_A_WORK" "$REPO_A_GIT"

REPO_B_WORK="$TMP_DIR/repo_b_work"
REPO_B_GIT="$TMP_DIR/repo_b.git"
mkdir -p "$REPO_B_WORK/packages/zip/src" "$REPO_B_WORK/packages/tar/src"
wf > "$REPO_B_WORK/packages/zip/pion.toml" <<'EOF'
[package]
name = "zip"
version = "0.1.0"
EOF
wf > "$REPO_B_WORK/packages/zip/src/lib.pion" <<'EOF'
pub fn archive_open() -> Int { 202 }
EOF
wf > "$REPO_B_WORK/packages/tar/pion.toml" <<'EOF'
[package]
name = "tar"
version = "0.1.0"

[dependencies]
zip = { path = "../zip" }
EOF
wf > "$REPO_B_WORK/packages/tar/src/lib.pion" <<'EOF'
import "zip"
pub fn untar() -> Int { zip::archive_open() }
EOF
git_fixture_init "$REPO_B_WORK"
git -C "$REPO_B_WORK" add .
git -C "$REPO_B_WORK" -c user.email="test@example.com" -c user.name="Test" commit -q -m "repoB v1"
git -C "$REPO_B_WORK" tag tar-v1
wf > "$REPO_B_WORK/packages/zip/src/lib.pion" <<'EOF'
pub fn archive_open() -> Int { 203 }
EOF
git -C "$REPO_B_WORK" -c user.email="test@example.com" -c user.name="Test" commit -qam "repoB zip v2"
git -C "$REPO_B_WORK" tag zip-v2
git clone -q --bare "$REPO_B_WORK" "$REPO_B_GIT"

WS_XREPO="$TMP_DIR/ws_cross_repo_zip"
mkdir -p "$WS_XREPO/app/src"
wf > "$WS_XREPO/pion.toml" <<EOF
[workspace]
members = ["app"]

[workspace.dependencies]
pixels = { git = "file://$REPO_A_GIT", tag = "invar-v1", subdir = "packages/pixels" }
tar = { git = "file://$REPO_B_GIT", tag = "tar-v1", subdir = "packages/tar" }
zip = { git = "file://$REPO_B_GIT", tag = "zip-v2", subdir = "packages/zip" }
EOF
wf > "$WS_XREPO/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
pixels = { workspace = true }
tar = { workspace = true }
zip = { workspace = true }
EOF
wf > "$WS_XREPO/app/src/main.pion" <<'EOF'
import "pixels"
import "tar"
import "zip"

pub fn main(world : World) -> Int {
  io_println(
    world,
    "xrepo=" +
    pixels::decode_png().to_string() +
    "," +
    tar::untar().to_string() +
    "," +
    zip::archive_open().to_string(),
  )
  0
}
EOF
"$PIONC" check --json "$WS_XREPO" | grep -q '"ok":true'
run_native_and_wasm "$WS_XREPO/app" "xrepo=101,203,203" "xrepo_same_name_no_hijack"

# 21j. Simultaneous independent convergence of TWO monorepos sharing short name `zip`,
#      plus root-pin error attribution citing the declaring member path.
WS_DUAL="$TMP_DIR/ws_dual_mono_zip"
mkdir -p "$WS_DUAL/packages/m_a/src" "$WS_DUAL/packages/m_b/src" "$WS_DUAL/packages/app/src"
wf > "$WS_DUAL/pion.toml" <<'EOF'
[workspace]
members = ["packages/m_a", "packages/m_b", "packages/app"]
EOF
wf > "$WS_DUAL/packages/m_a/pion.toml" <<EOF
[package]
name = "m_a"
version = "0.1.0"

[dependencies]
zip = { git = "file://$REPO_A_GIT", tag = "invar-zip-v2", subdir = "packages/zip" }
EOF
wf > "$WS_DUAL/packages/m_a/src/lib.pion" <<'EOF'
import "zip"
pub fn va() -> Int { zip::invar_deflate() }
EOF
wf > "$WS_DUAL/packages/m_b/pion.toml" <<EOF
[package]
name = "m_b"
version = "0.1.0"

[dependencies]
zip = { git = "file://$REPO_B_GIT", tag = "zip-v2", subdir = "packages/zip" }
EOF
wf > "$WS_DUAL/packages/m_b/src/lib.pion" <<'EOF'
import "zip"
pub fn vb() -> Int { zip::archive_open() }
EOF
wf > "$WS_DUAL/packages/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
pixels = { git = "file://$REPO_A_GIT", tag = "invar-v1", subdir = "packages/pixels" }
tar = { git = "file://$REPO_B_GIT", tag = "tar-v1", subdir = "packages/tar" }
EOF
wf > "$WS_DUAL/packages/app/src/main.pion" <<'EOF'
import "pixels"
import "tar"

pub fn main(world : World) -> Int {
  io_println(world, "dual=" + pixels::decode_png().to_string() + "," + tar::untar().to_string())
  0
}
EOF
"$PIONC" check --json "$WS_DUAL" | grep -q '"ok":true'
run_native_and_wasm "$WS_DUAL/packages/app" "dual=102,203" "dual_mono_zip_converge"

# Error attribution: broken git tag in sibling member `packages/bad_sib` cites `declared in packages/bad_sib`
WS_BAD_SIB="$TMP_DIR/ws_bad_sib_attr"
mkdir -p "$WS_BAD_SIB/packages/bad_sib/src" "$WS_BAD_SIB/packages/app/src"
wf > "$WS_BAD_SIB/pion.toml" <<'EOF'
[workspace]
members = ["packages/bad_sib", "packages/app"]
EOF
wf > "$WS_BAD_SIB/packages/bad_sib/pion.toml" <<EOF
[package]
name = "bad_sib"
version = "0.1.0"

[dependencies]
proxy = { git = "file://$MONO_GIT", tag = "no-such-tag-r1400", subdir = "packages/proxy" }
EOF
wf > "$WS_BAD_SIB/packages/bad_sib/src/lib.pion" <<'EOF'
pub fn unused() -> Int { 0 }
EOF
wf > "$WS_BAD_SIB/packages/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
shadowsocks = { git = "file://$MONO_GIT", tag = "ss-v0.1.0", subdir = "packages/shadowsocks" }
EOF
wf > "$WS_BAD_SIB/packages/app/src/main.pion" <<'EOF'
import "shadowsocks"
pub fn main() -> Int { shadowsocks::ss_tag() }
EOF
set +e
BAD_SIB_OUT="$("$PIONC" check --json "$WS_BAD_SIB/packages/app" 2>&1)"
BAD_SIB_RC=$?
set -e
if [ "$BAD_SIB_RC" -eq 0 ] || ! printf '%s' "$BAD_SIB_OUT" | grep -q 'declared in packages/bad_sib'; then
  echo "FAIL: broken sibling root pin error did not attribute declaring member! rc=$BAD_SIB_RC out=$BAD_SIB_OUT" >&2
  exit 1
fi

# 21k. Same-repo URL spelling variance (`.git` suffix omitted via auto-.git & symlink,
#      `file://localhost/.../`) MUST still converge diamond types onto one `canon_id`.
REPO_A_NO_DOTGIT="$TMP_DIR/repo_a"
WS_DOTGIT="$TMP_DIR/ws_dotgit_equiv"
mkdir -p "$WS_DOTGIT/src"
wf > "$WS_DOTGIT/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
pixels = { git = "file://$REPO_A_NO_DOTGIT", tag = "invar-v1", subdir = "packages/pixels" }
zip = { git = "file://localhost$REPO_A_GIT/", tag = "invar-zip-v2", subdir = "packages/zip" }
EOF
wf > "$WS_DOTGIT/src/main.pion" <<'EOF'
import "pixels"
import "zip"

pub fn main(world : World) -> Int {
  io_println(world, "dotgit=" + pixels::read_tok(zip::mk_tok()).to_string() + "," + pixels::decode_png().to_string())
  0
}
EOF
"$PIONC" check --json "$WS_DOTGIT" | grep -q '"ok":true'
run_native_and_wasm "$WS_DOTGIT" "dotgit=102,102" "same_repo_dotgit_equiv"

# 21l. Same-repo different `subdir` (`vendor/zip` vs `packages/zip`) MUST NOT hijack
#      `packages/pixels -> ../zip`.
WS_SUBDIR="$TMP_DIR/ws_same_repo_diff_subdir"
mkdir -p "$WS_SUBDIR/src"
wf > "$WS_SUBDIR/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
pixels = { git = "file://$REPO_A_GIT", tag = "invar-v1", subdir = "packages/pixels" }
zip = { git = "file://$REPO_A_GIT", tag = "invar-v1", subdir = "vendor/zip" }
EOF
wf > "$WS_SUBDIR/src/main.pion" <<'EOF'
import "pixels"
import "zip"

pub fn main(world : World) -> Int {
  io_println(world, "sub=" + pixels::decode_png().to_string() + "," + zip::vendor_zip_id().to_string())
  0
}
EOF
"$PIONC" check --json "$WS_SUBDIR" | grep -q '"ok":true'
run_native_and_wasm "$WS_SUBDIR" "sub=101,999" "same_repo_diff_subdir_no_hijack"

# 21m. Synthetic non-git external cache path (`git_origin == None`): Tier-1 local member
#      still takes precedence over Tier-2 git dep.
SYNTH_EXT="$PION_CACHE_DIR/git/synth_ext_r1400"
mkdir -p "$SYNTH_EXT/consumer/src" "$SYNTH_EXT/synth_dep/src"
wf > "$SYNTH_EXT/synth_dep/pion.toml" <<'EOF'
[package]
name = "synth_dep"
version = "0.1.0"
EOF
wf > "$SYNTH_EXT/synth_dep/src/lib.pion" <<'EOF'
pub fn num() -> Int { 1 }
EOF
wf > "$SYNTH_EXT/consumer/pion.toml" <<'EOF'
[package]
name = "synth_consumer"
version = "0.1.0"

[dependencies]
synth_dep = { path = "../synth_dep" }
EOF
wf > "$SYNTH_EXT/consumer/src/lib.pion" <<'EOF'
import "synth_dep"
pub fn read_val() -> Int { synth_dep::num() }
EOF
WS_SYNTH="$TMP_DIR/ws_synth_tier1_gt_tier2"
mkdir -p "$WS_SYNTH/packages/synth_dep/src" "$WS_SYNTH/packages/other/src" "$WS_SYNTH/packages/app/src"
wf > "$WS_SYNTH/pion.toml" <<'EOF'
[workspace]
members = ["packages/synth_dep", "packages/other", "packages/app"]
EOF
wf > "$WS_SYNTH/packages/synth_dep/pion.toml" <<'EOF'
[package]
name = "synth_dep"
version = "0.1.0"
EOF
wf > "$WS_SYNTH/packages/synth_dep/src/lib.pion" <<'EOF'
pub fn num() -> Int { 42 }
EOF
wf > "$WS_SYNTH/packages/other/pion.toml" <<EOF
[package]
name = "other"
version = "0.1.0"

[dependencies]
synth_dep = { git = "file://$REPO_A_GIT", tag = "invar-v1", subdir = "packages/zip" }
EOF
wf > "$WS_SYNTH/packages/other/src/lib.pion" <<'EOF'
pub fn unused() -> Int { 0 }
EOF
wf > "$WS_SYNTH/packages/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
synth_consumer = { path = "$SYNTH_EXT/consumer" }
EOF
wf > "$WS_SYNTH/packages/app/src/main.pion" <<'EOF'
import "synth_consumer"
pub fn main(world : World) -> Int {
  io_println(world, "synth=" + synth_consumer::read_val().to_string())
  0
}
EOF
run_native_and_wasm "$WS_SYNTH/packages/app" "synth=42" "synth_non_git_tier1_wins"

# 21n. Standalone root broken pin cites `declared in root package` (not `.`), and
#      git+path split E_TYPE_MISMATCH fixit advises switching consumed packages to path deps.
WS_ROOT_ATTR="$TMP_DIR/ws_root_pkg_attr"
mkdir -p "$WS_ROOT_ATTR/src"
wf > "$WS_ROOT_ATTR/pion.toml" <<EOF
[package]
name = "standalone_app"
version = "0.1.0"

[dependencies]
pixels = { git = "file://$REPO_A_GIT", tag = "invar-v1", subdir = "packages/pixels" }
zip = { git = "file://$REPO_A_GIT", tag = "no-such-root-tag", subdir = "packages/zip" }
EOF
wf > "$WS_ROOT_ATTR/src/main.pion" <<'EOF'
import "pixels"
pub fn main() -> Int { pixels::decode_png() }
EOF
set +e
ROOT_ATTR_OUT="$("$PIONC" check --json "$WS_ROOT_ATTR" 2>&1)"
ROOT_ATTR_RC=$?
set -e
if [ "$ROOT_ATTR_RC" -eq 0 ] || ! printf '%s' "$ROOT_ATTR_OUT" | grep -q 'declared in root package'; then
  echo "FAIL: standalone root broken pin error did not cite 'declared in root package'! rc=$ROOT_ATTR_RC out=$ROOT_ATTR_OUT" >&2
  exit 1
fi

WS_LOCAL_SPLIT="$TMP_DIR/ws_local_vs_git_fixit"
mkdir -p "$WS_LOCAL_SPLIT/zip/src" "$WS_LOCAL_SPLIT/app/src"
wf > "$WS_LOCAL_SPLIT/pion.toml" <<'EOF'
[workspace]
members = ["zip", "app"]
EOF
wf > "$WS_LOCAL_SPLIT/zip/pion.toml" <<'EOF'
[package]
name = "zip"
version = "0.1.0"
EOF
wf > "$WS_LOCAL_SPLIT/zip/src/lib.pion" <<'EOF'
pub struct ZipTok {
  pub v : Int
}
pub fn mk_tok() -> ZipTok { ZipTok::{ v: 55 } }
EOF
wf > "$WS_LOCAL_SPLIT/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
pixels = { git = "file://$REPO_A_GIT", tag = "invar-v1", subdir = "packages/pixels" }
zip = { path = "../zip" }
EOF
wf > "$WS_LOCAL_SPLIT/app/src/main.pion" <<'EOF'
import "pixels"
import "zip"
pub fn main() -> Int { pixels::read_tok(zip::mk_tok()) }
EOF
set +e
LOCAL_SPLIT_OUT="$("$PIONC" check --json "$WS_LOCAL_SPLIT/app" 2>&1)"
LOCAL_SPLIT_RC=$?
set -e
if [ "$LOCAL_SPLIT_RC" -eq 0 ] || \
   ! printf '%s' "$LOCAL_SPLIT_OUT" | grep -q 'E_TYPE_MISMATCH' || \
   ! printf '%s' "$LOCAL_SPLIT_OUT" | grep -q 'switch all consumed packages from that repo to local path dependencies'; then
  echo "FAIL: git+path split E_TYPE_MISMATCH fixit missing local-dev guidance! rc=$LOCAL_SPLIT_RC out=$LOCAL_SPLIT_OUT" >&2
  exit 1
fi
echo "21. Monorepo diamond same-repo+same-subdir root_pins (URL equivalence, subdir isolation, synthetic tier1>tier2, root package attribution, local-dev fixit) -> OK"

flush_wasm_batch
  flush_wasm_batch
}

git_and_lock_cases() {
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
  e2e_seed_ccver "$CAS_DIR"
  export PION_CACHE_DIR="$CAS_DIR"
  WASM_BATCH_TSV="$TMP_DIR/wb.tsv"
  : > "$WASM_BATCH_TSV"
# 4. Git dependency alias, legacy v1 `pion.lock` compatibility, `--locked` & `--offline`
# ============================================================================
GIT_REPO="$TMP_DIR/git_json_repo"
mkdir -p "$GIT_REPO/packages/json/src"
wf > "$GIT_REPO/packages/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "1.0.0"
EOF
wf > "$GIT_REPO/packages/json/src/lib.pion" <<'EOF'
pub fn ver() -> Int { 10 }
EOF
git_fixture_init "$GIT_REPO"
git -C "$GIT_REPO" config user.email "test@pion.dev"
git -C "$GIT_REPO" config user.name "Pion Test"
git -C "$GIT_REPO" add .
git -C "$GIT_REPO" commit -q -m "v1"
git -C "$GIT_REPO" tag v1
REV_V1="$(git -C "$GIT_REPO" rev-parse HEAD)"

wf > "$GIT_REPO/packages/json/src/lib.pion" <<'EOF'
pub fn ver() -> Int { 20 }
EOF
git -C "$GIT_REPO" add .
git -C "$GIT_REPO" commit -q -m "v2"
git -C "$GIT_REPO" tag v2
REV_V2="$(git -C "$GIT_REPO" rev-parse HEAD)"

mkdir -p "$TMP_DIR/git_app/src"
wf > "$TMP_DIR/git_app/pion.toml" <<EOF
[package]
name = "git_app"
version = "0.1.0"

[dependencies]
j_v1 = { package = "json", git = "file://$GIT_REPO", tag = "v1", subdir = "packages/json" }
j_v2 = { package = "json", git = "file://$GIT_REPO", tag = "v2", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/git_app/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/git_app/pion.lock" <<EOF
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
# 11. `pionc update <alias>` (git + registry), `pionc remove <alias>` fallback,
#     and legacy `pion.lock` normalized subdir equivalence under `--locked`
# ============================================================================
# 11a: Two git branches of same `json` package -> `pionc update j_b1` updates ONLY j_b1
GIT_UPD="$TMP_DIR/git_upd_repo"
mkdir -p "$GIT_UPD/packages/json/src"
wf > "$GIT_UPD/packages/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "1.0.0"
EOF
wf > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 1 }
EOF
git_fixture_init "$GIT_UPD"
git -C "$GIT_UPD" config user.email "test@pion.dev"
git -C "$GIT_UPD" config user.name "Pion Test"
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "base"
git -C "$GIT_UPD" checkout -q -b b1
wf > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 11 }
EOF
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "b1-v1"
B1_OLD="$(git -C "$GIT_UPD" rev-parse HEAD)"

git -C "$GIT_UPD" checkout -q -b b2 HEAD~1
wf > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 21 }
EOF
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "b2-v1"
B2_OLD="$(git -C "$GIT_UPD" rev-parse HEAD)"

mkdir -p "$TMP_DIR/upd_app/src"
wf > "$TMP_DIR/upd_app/pion.toml" <<EOF
[package]
name = "upd_app"
version = "0.1.0"

[dependencies]
j_b1 = { package = "json", git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
j_b2 = { package = "json", git = "file://$GIT_UPD", branch = "b2", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/upd_app/src/main.pion" <<'EOF'
import "j_b1"
import "j_b2"

pub fn main() -> Int { j_b1::v() + j_b2::v() }
EOF
"$PIONC" fetch "$TMP_DIR/upd_app" >/dev/null

# Advance BOTH branches upstream
git -C "$GIT_UPD" checkout -q b1
wf > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
pub fn v() -> Int { 12 }
EOF
git -C "$GIT_UPD" add .
git -C "$GIT_UPD" commit -q -m "b1-v2"
B1_NEW="$(git -C "$GIT_UPD" rev-parse HEAD)"

git -C "$GIT_UPD" checkout -q b2
wf > "$GIT_UPD/packages/json/src/lib.pion" <<'EOF'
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
wf > "$TMP_DIR/upd_app/src/main.pion" <<'EOF'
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
wf > "$REG_IDX/index/json.toml" <<EOF
name = "json"
version = "0.2.0"
git = "file://$GIT_UPD"
tag = "v0.2.0"
subdir = "packages/json"
EOF
git_fixture_init "$REG_IDX"
git -C "$REG_IDX" config user.email "test@pion.dev"
git -C "$REG_IDX" config user.name "Pion Test"
git -C "$REG_IDX" add .
git -C "$REG_IDX" commit -q -m "index"

mkdir -p "$TMP_DIR/reg_app/src"
wf > "$TMP_DIR/reg_app/pion.toml" <<EOF
[package]
name = "reg_app"
version = "0.1.0"

[dependencies]
my_reg = { package = "json", git = "file://$GIT_UPD", tag = "v0.1.0", subdir = "packages/json", version = "0.1.0", registry = "file://$REG_IDX" }
EOF
wf > "$TMP_DIR/reg_app/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/lock_cli_app/pion.toml" <<EOF
[package]
name = "lock_cli_app"
version = "0.1.0"

[dependencies]
j = { package = "json", git = "file://$GIT_REPO", tag = "v1", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/lock_cli_app/src/main.pion" <<'EOF'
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
# 15. `pionc remove` preserves `pion.lock` when graph load fails (transitive path dep pin)
# ============================================================================
mkdir -p "$TMP_DIR/rm_shared/helper/src" "$TMP_DIR/rm_shared/app/src"
wf > "$TMP_DIR/rm_shared/helper/pion.toml" <<EOF
[package]
name = "helper"
version = "0.1.0"

[dependencies]
j_inner = { package = "json", git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/rm_shared/helper/src/lib.pion" <<'EOF'
import "j_inner"
pub fn hv() -> Int { j_inner::v() }
EOF
wf > "$TMP_DIR/rm_shared/app/pion.toml" <<EOF
[package]
name = "rm_shared"
version = "0.1.0"

[dependencies]
helper = { path = "../helper" }
j2 = { package = "json", git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/rm_shared/app/src/main.pion" <<'EOF'
import "helper"
import "j2"
pub fn main() -> Int { helper::hv() + j2::v() }
EOF
"$PIONC" fetch "$TMP_DIR/rm_shared/app" >/dev/null
# Add an unrelated broken dep so remove cannot load the full graph
wf >> "$TMP_DIR/rm_shared/app/pion.toml" <<'EOF'
broken_dep = { path = "../missing_dir_xyz" }
EOF
"$PIONC" remove --json j2 "$TMP_DIR/rm_shared/app" | grep -q '"ok":true'
# Restore broken_dep and remove j2 import; transitive helper pin MUST still pass --locked --offline!
sed '/broken_dep/d' "$TMP_DIR/rm_shared/app/pion.toml" > "$TMP_DIR/rm_shared/app/pion.toml.clean"
mv "$TMP_DIR/rm_shared/app/pion.toml.clean" "$TMP_DIR/rm_shared/app/pion.toml"
wf > "$TMP_DIR/rm_shared/app/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/ws_upd/pion.toml" <<EOF
[workspace]
members = ["mem_a", "mem_b"]

[workspace.dependencies]
my_reg = { package = "json", git = "file://$GIT_UPD", tag = "v0.1.0", subdir = "packages/json", version = "0.1.0", registry = "file://$REG_IDX" }
EOF
wf > "$TMP_DIR/ws_upd/mem_a/pion.toml" <<EOF
[package]
name = "mem_a"
version = "0.1.0"

[dependencies]
ja = { package = "json", git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
my_reg = { workspace = true }
EOF
wf > "$TMP_DIR/ws_upd/mem_a/src/lib.pion" <<'EOF'
import "ja"
import "my_reg"
pub fn fa() -> Int { ja::v() + my_reg::v() }
EOF
wf > "$TMP_DIR/ws_upd/mem_b/pion.toml" <<EOF
[package]
name = "mem_b"
version = "0.1.0"

[dependencies]
jb = { package = "json", git = "file://$GIT_UPD", tag = "v0.1.0", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/ws_upd/mem_b/src/lib.pion" <<'EOF'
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
wf > "$GIT_BRK/pion.toml" <<'EOF'
[package]
name = "brklib"
version = "0.1.0"
EOF
wf > "$GIT_BRK/src/lib.pion" <<'EOF'
pub fn common() -> Int { 1 }
pub fn only_v1() -> Int { 2 }
EOF
git_fixture_init "$GIT_BRK"
git -C "$GIT_BRK" add .
git -C "$GIT_BRK" -c user.email="test@pion.dev" -c user.name="Pion Test" commit -q -m "v1"
git -C "$GIT_BRK" tag v1
wf > "$GIT_BRK/src/lib.pion" <<'EOF'
pub fn common() -> Int { 10 }
EOF
git -C "$GIT_BRK" add .
git -C "$GIT_BRK" -c user.email="test@pion.dev" -c user.name="Pion Test" commit -q -m "v2-breaks-only-v1"
git -C "$GIT_BRK" tag v2

REG_BRK="$TMP_DIR/reg_brk_idx"
mkdir -p "$REG_BRK/index"
wf > "$REG_BRK/index/brklib.toml" <<EOF
name = "brklib"
version = "0.2.0"
git = "file://$GIT_BRK"
tag = "v2"
EOF
git_fixture_init "$REG_BRK"
git -C "$REG_BRK" add .
git -C "$REG_BRK" -c user.email="test@pion.dev" -c user.name="Pion Test" commit -q -m "idx"

mkdir -p "$TMP_DIR/ws_brk/ma/src" "$TMP_DIR/ws_brk/mb/src"
wf > "$TMP_DIR/ws_brk/pion.toml" <<EOF
[workspace]
members = ["ma", "mb"]

[workspace.dependencies]
my_brk = { package = "brklib", git = "file://$GIT_BRK", tag = "v1", version = "0.1.0", registry = "file://$REG_BRK" }
EOF
wf > "$TMP_DIR/ws_brk/ma_real_pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"

[dependencies]
my_brk = { workspace = true }
EOF
ln -s "$TMP_DIR/ws_brk/ma_real_pion.toml" "$TMP_DIR/ws_brk/ma/pion.toml"
wf > "$TMP_DIR/ws_brk/ma/src/lib.pion" <<'EOF'
import "my_brk"
pub fn fa() -> Int { my_brk::common() }
EOF
wf > "$TMP_DIR/ws_brk/mb/pion.toml" <<'EOF'
[package]
name = "mb"
version = "0.1.0"

[dependencies]
my_brk = { workspace = true }
EOF
wf > "$TMP_DIR/ws_brk/mb/src/lib.pion" <<'EOF'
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
wf > "$GIT_FLT/pion.toml" <<'EOF'
[package]
name = "fltlib"
version = "0.1.0"
EOF
wf > "$GIT_FLT/src/lib.pion" <<'EOF'
pub fn v() -> Int { 1 }
EOF
git_fixture_init "$GIT_FLT"
git -C "$GIT_FLT" add .
git -C "$GIT_FLT" -c user.email="test@pion.dev" -c user.name="Pion Test" commit -q -m "stable-X"
git -C "$GIT_FLT" checkout -q -b stable
FLT_X="$(git -C "$GIT_FLT" rev-parse HEAD)"

REG_FLT="$TMP_DIR/reg_flt_idx"
mkdir -p "$REG_FLT/index"
wf > "$REG_FLT/index/fltlib.toml" <<EOF
name = "fltlib"
version = "0.1.0"
git = "file://$GIT_FLT"
branch = "stable"
EOF
git_fixture_init "$REG_FLT"
git -C "$REG_FLT" add .
git -C "$REG_FLT" -c user.email="test@pion.dev" -c user.name="Pion Test" commit -q -m "idx-v1"

mkdir -p "$TMP_DIR/ws_flt/ma/src" "$TMP_DIR/ws_flt/mb/src"
wf > "$TMP_DIR/ws_flt/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
wf > "$TMP_DIR/ws_flt/ma/pion.toml" <<EOF
[package]
name = "ma"
version = "0.1.0"

[dependencies]
my_flt = { package = "fltlib", git = "file://$GIT_FLT", branch = "stable", version = "0.1.0", registry = "file://$REG_FLT" }
EOF
wf > "$TMP_DIR/ws_flt/ma/src/lib.pion" <<'EOF'
import "my_flt"
pub fn fa() -> Int { my_flt::v() }
EOF
wf > "$TMP_DIR/ws_flt/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
fb_dep = { package = "fltlib", git = "file://$GIT_FLT", branch = "stable" }
EOF
wf > "$TMP_DIR/ws_flt/mb/src/lib.pion" <<'EOF'
import "fb_dep"
pub fn fb() -> Int { fb_dep::v() }
EOF
"$PIONC" fetch "$TMP_DIR/ws_flt" >/dev/null

# Advance upstream `stable` to Y and publish tag `v2` (at Z) in registry
wf > "$GIT_FLT/src/lib.pion" <<'EOF'
pub fn v() -> Int { 99 }
EOF
git -C "$GIT_FLT" add .
git -C "$GIT_FLT" -c user.email="test@pion.dev" -c user.name="Pion Test" commit -q -m "stable-Y"
FLT_Y="$(git -C "$GIT_FLT" rev-parse HEAD)"

git -C "$GIT_FLT" checkout -q -b rel_v2 "$FLT_X"
wf > "$GIT_FLT/src/lib.pion" <<'EOF'
pub fn v() -> Int { 2 }
EOF
git -C "$GIT_FLT" add .
git -C "$GIT_FLT" -c user.email="test@pion.dev" -c user.name="Pion Test" commit -q -m "tag-v2"
git -C "$GIT_FLT" tag v2
FLT_Z="$(git -C "$GIT_FLT" rev-parse HEAD)"
git -C "$GIT_FLT" checkout -q stable

wf > "$REG_FLT/index/fltlib.toml" <<EOF
name = "fltlib"
version = "0.2.0"
git = "file://$GIT_FLT"
tag = "v2"
EOF
git -C "$REG_FLT" add .
git -C "$REG_FLT" -c user.email="test@pion.dev" -c user.name="Pion Test" commit -q -m "idx-v2"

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
wf > "$TMP_DIR/sym_test_real/pion.toml" <<'EOF'
[package]
name = "sym_test"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sym_test_real/src/lib.pion" <<'EOF'
pub fn add(a : Int, b : Int) -> Int { a + b }

test "symlinked root runs tests" {
  if add(2, 3) != 5 {
    abort("bad sum")
  }
}
EOF
ln -s "$TMP_DIR/sym_test_real" "$TMP_DIR/sym_test_link"
SYM_TEST_JSON="$("$PIONC" test --json "$TMP_DIR/sym_test_link")"
SYM_TEST_OK="$(printf '%s' "$SYM_TEST_JSON" | python3 -S -c 'import json,sys; d=json.load(sys.stdin); print("OK" if d["ok"] and d["passed"]>=1 and d["deps_skipped"]==0 else "BAD")')"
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
  wf > "$TMP_DIR/ws_ro/pion.toml" <<'EOF'
[workspace]
members = ["m"]
EOF
  wf > "$TMP_DIR/ws_ro/m/pion.toml" <<EOF
[package]
name = "m"
version = "0.1.0"

[dependencies]
j = { package = "json", git = "file://$GIT_REPO", tag = "v1", subdir = "packages/json" }
EOF
  wf > "$TMP_DIR/ws_ro/m/src/lib.pion" <<'EOF'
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
wf > "$TMP_DIR/sym_diag_real/pion.toml" <<'EOF'
[workspace]
members = ["pkg_a", "pkg_b"]
EOF
wf > "$TMP_DIR/sym_diag_real/pkg_a/pion.toml" <<'EOF'
[package]
name = "pkg_a"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sym_diag_real/pkg_a/src/lib.pion" <<'EOF'
pub fn bad_a() -> Int { "not_int" }
EOF
wf > "$TMP_DIR/sym_diag_real/pkg_b/pion.toml" <<'EOF'
[package]
name = "pkg_b"
version = "0.1.0"

[dependencies]
pkg_a = { path = "../pkg_a" }
EOF
wf > "$TMP_DIR/sym_diag_real/pkg_b/src/lib.pion" <<'EOF'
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
SYM_DIAG_OK="$(printf '%s' "$SYM_DIAG_JSON" | python3 -S -c 'import json,sys; p=sys.argv[1]; d=json.load(sys.stdin); fs={x["file"] for x in d["diagnostics"]}; efs={e["file"] for x in d["diagnostics"] for e in x.get("edits",[]) if e.get("file")}; want={p+"/pkg_a/src/lib.pion", p+"/pkg_b/src/lib.pion"}; ok=(fs==want and all(f.startswith(p+"/") for f in efs)); print("OK" if ok else f"BAD fs={fs} efs={efs}")' "$TMP_DIR/sym_diag_link")"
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
wf > "$TMP_DIR/sym_rel/real/packages/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sym_rel/real/packages/lib/src/lib.pion" <<'EOF'
pub fn num() -> Int { 111 }
EOF
wf > "$TMP_DIR/sym_rel/view/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sym_rel/view/lib/src/lib.pion" <<'EOF'
pub fn num() -> Int { 999 }
EOF
wf > "$TMP_DIR/sym_rel/real/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib = { path = "../lib" }
EOF
wf > "$TMP_DIR/sym_rel/real/packages/app/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/ws_add/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
wf > "$TMP_DIR/ws_add/ma/pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"
EOF
wf > "$TMP_DIR/ws_add/ma/src/lib.pion" <<'EOF'
pub fn fa() -> Int { 1 }
EOF
wf > "$TMP_DIR/ws_add/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
json = { git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/ws_add/mb/src/lib.pion" <<'EOF'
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
wf > "$TMP_DIR/sym_lock/app/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
j = { package = "json", git = "file://$GIT_REPO", tag = "v1", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/sym_lock/app/src/main.pion" <<'EOF'
import "j"
pub fn main() -> Int { j::ver() }
EOF
"$PIONC" fetch "$TMP_DIR/sym_lock/app" >/dev/null
mv "$TMP_DIR/sym_lock/app/pion.lock" "$TMP_DIR/sym_lock/real_pion.lock"
ln -s "$TMP_DIR/sym_lock/real_pion.lock" "$TMP_DIR/sym_lock/app/pion.lock"
SYM_LOCK_BEFORE="$(cat "$TMP_DIR/sym_lock/app/pion.lock")"
# Add a missing path dep so `pionc update` fails early during workspace load (before writing lock)
wf >> "$TMP_DIR/sym_lock/app/pion.toml" <<'EOF'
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
wf > "$TMP_DIR/ws_ext_sym/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
wf > "$TMP_DIR/ws_ext_sym/ma/pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"
EOF
wf > "$TMP_DIR/ws_ext_sym/ma/src/lib.pion" <<'EOF'
pub fn fa() -> Int { 1 }
EOF
wf > "$TMP_DIR/ws_ext_sym/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
json = { git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/ws_ext_sym/mb/src/lib.pion" <<'EOF'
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
wf > "$TMP_DIR/sym_add/real2/packages/lib/pion.toml" <<'EOF'
[package]
name = "lib"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sym_add/real2/packages/lib/src/lib.pion" <<'EOF'
pub fn val_r7() -> Int { 777 }
EOF
wf > "$TMP_DIR/sym_add/real2/packages/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sym_add/real2/packages/app/src/main.pion" <<'EOF'
pub fn main(world : World) -> Int {
  io_println(world, "init")
  0
}
EOF
ln -s "$TMP_DIR/sym_add/real2/packages/app" "$TMP_DIR/sym_add/view2/app"
"$PIONC" add --json lib --path ../lib "$TMP_DIR/sym_add/view2/app" | grep -q '"ok":true'
wf > "$TMP_DIR/sym_add/real2/packages/app/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/ws_out_sym/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
wf > "$TMP_DIR/ext_member/ma/pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"
EOF
wf > "$TMP_DIR/ext_member/ma/src/lib.pion" <<'EOF'
pub fn fa_out() -> Int { 2 }
EOF
ln -s "$TMP_DIR/ext_member/ma" "$TMP_DIR/ws_out_sym/ma"
wf > "$TMP_DIR/ws_out_sym/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
json = { git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/ws_out_sym/mb/src/lib.pion" <<'EOF'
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
wf > "$TMP_DIR/ws_missing_sib/pion.toml" <<'EOF'
[workspace]
members = ["ma", "mb"]
EOF
wf > "$TMP_DIR/ws_missing_sib/ma/pion.toml" <<'EOF'
[package]
name = "ma"
version = "0.1.0"
EOF
wf > "$TMP_DIR/ws_missing_sib/ma/src/lib.pion" <<'EOF'
pub fn ma_fn() -> Int { 1 }
EOF
wf > "$TMP_DIR/ws_missing_sib/mb/pion.toml" <<EOF
[package]
name = "mb"
version = "0.1.0"

[dependencies]
json = { git = "file://$GIT_UPD", branch = "b1", subdir = "packages/json" }
EOF
wf > "$TMP_DIR/ws_missing_sib/mb/src/lib.pion" <<'EOF'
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

# 20. Legacy pre-upgrade writable git checkout in checkouts/<rev> is repaired once in-place (even under --locked --offline),
#     and symlinked checkout entries (both checkouts/<rev> and sparse/<rev>) are rejected fail-closed without touching target.
SP_CO="$PION_CACHE_DIR/git/sparse/$REV_V1"
SP_RO="$SP_CO.ro"
LEG_CO="$PION_CACHE_DIR/git/checkouts/$REV_V1"
LEG_RO="$LEG_CO.ro"
if [ -f "$SP_RO" ] && [ -d "$SP_CO" ] && [ ! -e "$LEG_CO" ]; then
  # Move the sparse checkout into checkouts/<rev> without .ro to simulate a pre-upgrade legacy full checkout.
  mkdir -p "$PION_CACHE_DIR/git/checkouts"
  mv "$SP_CO" "$LEG_CO"
  rm -f "$SP_RO"
fi
LEG_FILE="$LEG_CO/packages/json/src/lib.pion"
if [ ! -f "$LEG_FILE" ]; then
  echo "FAIL: expected checkout file $LEG_FILE" >&2
  exit 1
fi
rm -f "$LEG_RO"
chmod 0644 "$LEG_FILE"
"$PIONC" fetch --locked --offline "$TMP_DIR/ws_out_sym" >/dev/null
if [ ! -f "$LEG_RO" ] || ! python3 -S -c 'import os, stat, sys; sys.exit(0 if (stat.S_IMODE(os.stat(sys.argv[1]).st_mode) & 0o222) == 0 else 1)' "$LEG_FILE"; then
  echo "FAIL: legacy writable checkout was not re-sealed under fetch --locked --offline!" >&2
  ls -la "$LEG_CO" "$LEG_FILE" >&2 || true
  exit 1
fi
# Symlink guard: replacing checkouts/<rev> or sparse/<rev> with a symlink must fail closed and leave target .git & files untouched.
for SYM_NS in checkouts sparse; do
  SYM_CAS="$TMP_DIR/cas_sym_co_guard_$SYM_NS"
  mkdir -p "$SYM_CAS/git/$SYM_NS"
  SYM_TARGET="$TMP_DIR/sym_co_target_$SYM_NS"
  mkdir -p "$SYM_TARGET/.git"
  printf 'ref: refs/heads/main\n' > "$SYM_TARGET/.git/HEAD"
  printf 'keep\n' > "$SYM_TARGET/sentinel.txt"
  chmod 0644 "$SYM_TARGET/sentinel.txt"
  ln -s "$SYM_TARGET" "$SYM_CAS/git/$SYM_NS/$REV_V1"
  set +e
  SYM_CO_OUT="$(PION_CACHE_DIR="$SYM_CAS" "$PIONC" fetch --locked --offline "$TMP_DIR/ws_out_sym" 2>&1)"
  SYM_CO_RC=$?
  set -e
  if [ "$SYM_CO_RC" -eq 0 ] || [ ! -f "$SYM_TARGET/.git/HEAD" ] || [ -e "$SYM_CAS/git/$SYM_NS/$REV_V1.ro" ] || \
     ! python3 -S -c 'import os, stat, sys; sys.exit(0 if (stat.S_IMODE(os.stat(sys.argv[1]).st_mode) & 0o200) != 0 else 1)' "$SYM_TARGET/sentinel.txt"; then
    echo "FAIL: symlinked $SYM_NS checkout was not rejected fail-closed or modified symlink target! rc=$SYM_CO_RC out=$SYM_CO_OUT" >&2
    exit 1
  fi
done
flush_wasm_batch
echo "20. Legacy writable git checkout repair & symlink fail-closed guard (checkouts+sparse) under fetch --locked --offline -> OK"
  flush_wasm_batch
}

alias_lean_dup_cases() {
  CAS_DIR="$TMP_DIR/cas"
  mkdir -p "$CAS_DIR"
  e2e_seed_ccver "$CAS_DIR"
  export PION_CACHE_DIR="$CAS_DIR"
  WASM_BATCH_TSV="$TMP_DIR/wb.tsv"
  : > "$WASM_BATCH_TSV"
# 1. Diamond same-source dual-alias (lib_a uses `j1`, lib_b uses `j2` -> same
#    physical `json` package -> `j1::Doc` == `j2::Doc`, Native + Wasm32)
# ============================================================================
mkdir -p "$TMP_DIR/diamond/vendor/json/src" \
         "$TMP_DIR/diamond/lib_a/src" \
         "$TMP_DIR/diamond/lib_b/src" \
         "$TMP_DIR/diamond/app/src"

wf > "$TMP_DIR/diamond/vendor/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
wf > "$TMP_DIR/diamond/vendor/json/src/lib.pion" <<'EOF'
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

wf > "$TMP_DIR/diamond/lib_a/pion.toml" <<'EOF'
[package]
name = "lib_a"
version = "0.1.0"

[dependencies]
j1 = { package = "json", path = "../vendor/json" }
EOF
wf > "$TMP_DIR/diamond/lib_a/src/lib.pion" <<'EOF'
import "j1"

pub fn produce(n : Int) -> j1::Doc {
  j1::make_doc(n + 10)
}
EOF

wf > "$TMP_DIR/diamond/lib_b/pion.toml" <<'EOF'
[package]
name = "lib_b"
version = "0.1.0"

[dependencies]
j2 = { package = "json", path = "../vendor/json" }
EOF
wf > "$TMP_DIR/diamond/lib_b/src/lib.pion" <<'EOF'
import "j2"

pub fn consume(d : j2::Doc) -> Int {
  j2::read_doc(d) * 2
}
EOF

wf > "$TMP_DIR/diamond/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib_a = { path = "../lib_a" }
lib_b = { path = "../lib_b" }
EOF
wf > "$TMP_DIR/diamond/app/src/main.pion" <<'EOF'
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

wf > "$TMP_DIR/coexist/local_json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
wf > "$TMP_DIR/coexist/local_json/src/lib.pion" <<'EOF'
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

wf > "$TMP_DIR/coexist/ext_json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.2.0"
EOF
wf > "$TMP_DIR/coexist/ext_json/src/lib.pion" <<'EOF'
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

wf > "$TMP_DIR/coexist/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
json = { path = "../local_json" }
ext_json = { package = "json", path = "../ext_json" }
EOF
wf > "$TMP_DIR/coexist/app/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/coexist_bad/app/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/coexist_wt2/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
json = { path = "../local_json" }
EOF
wf > "$TMP_DIR/coexist_wt2/app/src/main.pion" <<'EOF'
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
# 5. Declared `[package].name` mismatch guard
# ============================================================================
mkdir -p "$TMP_DIR/mismatch/real_pkg/src" "$TMP_DIR/mismatch/app/src"
wf > "$TMP_DIR/mismatch/real_pkg/pion.toml" <<'EOF'
[package]
name = "actual_name"
version = "0.1.0"
EOF
wf > "$TMP_DIR/mismatch/real_pkg/src/lib.pion" <<'EOF'
pub fn f() -> Int { 1 }
EOF
wf > "$TMP_DIR/mismatch/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
my_alias = { package = "wrong_name", path = "../real_pkg" }
EOF
wf > "$TMP_DIR/mismatch/app/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/c_dup/lib1/pion.toml" <<'EOF'
[package]
name = "clib"
version = "0.1.0"
EOF
wf > "$TMP_DIR/c_dup/lib1/src/lib.pion" <<'EOF'
pub extern "C" fn exp1() -> Int = "shared_c_export" {
  1
}
EOF
wf > "$TMP_DIR/c_dup/lib2/pion.toml" <<'EOF'
[package]
name = "clib"
version = "0.2.0"
EOF
wf > "$TMP_DIR/c_dup/lib2/src/lib.pion" <<'EOF'
pub extern "C" fn exp2() -> Int = "shared_c_export" {
  2
}
EOF
wf > "$TMP_DIR/c_dup/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
c1 = { package = "clib", path = "../lib1" }
c2 = { package = "clib", path = "../lib2" }
EOF
wf > "$TMP_DIR/c_dup/app/src/main.pion" <<'EOF'
import "c1"
import "c2"

pub fn main() -> Int {
  unsafe { c1::exp1() + c2::exp2() }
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
wf > "$TMP_DIR/ws_alias/pion.toml" <<'EOF'
[workspace]
members = ["app"]

[workspace.dependencies]
ws_json = { package = "json", path = "vendor/json" }
EOF
wf > "$TMP_DIR/ws_alias/vendor/json/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
wf > "$TMP_DIR/ws_alias/vendor/json/src/lib.pion" <<'EOF'
pub fn answer() -> Int { 77 }
EOF
wf > "$TMP_DIR/ws_alias/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ws_json = { workspace = true }
EOF
wf > "$TMP_DIR/ws_alias/app/src/main.pion" <<'EOF'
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

wf > "$TMP_DIR/swap/json_a/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
wf > "$TMP_DIR/swap/json_a/src/lib.pion" <<'EOF'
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

wf > "$TMP_DIR/swap/json_b/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.2.0"
EOF
wf > "$TMP_DIR/swap/json_b/src/lib.pion" <<'EOF'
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

wf > "$TMP_DIR/swap/mid/pion.toml" <<'EOF'
[package]
name = "mid"
version = "0.1.0"

[dependencies]
j = { package = "json", path = "../json_a" }
k = { package = "json", path = "../json_b" }
EOF
wf > "$TMP_DIR/swap/mid/src/lib.pion" <<'EOF'
import "j"
import "k"

pub fn f() -> j::Doc {
  j::make()
}

pub fn get() -> Int {
  j::read(j::make()) + k::read(k::make()) * 10
}
EOF

wf > "$TMP_DIR/swap/app_ty/pion.toml" <<'EOF'
[package]
name = "app_ty"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
ja = { package = "json", path = "../json_a" }
jb = { package = "json", path = "../json_b" }
EOF
wf > "$TMP_DIR/swap/app_ty/src/main.pion" <<'EOF'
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

wf > "$TMP_DIR/swap/app_val/pion.toml" <<'EOF'
[package]
name = "app_val"
version = "0.1.0"

[dependencies]
mid = { path = "../mid" }
EOF
wf > "$TMP_DIR/swap/app_val/src/main.pion" <<'EOF'
import "mid"

pub fn main(world : World) -> Int {
  io_println(world, "swap_val=" + mid::get().to_string())
  0
}
EOF

# Warm CAS before swap (check + native + wasm32)
PION_CACHE_DIR="$SWAP_CAS" "$PIONC" check --json "$TMP_DIR/swap/app_ty" | grep -q '"ok":true'
(export PION_CACHE_DIR="$SWAP_CAS"; run_native_and_wasm "$TMP_DIR/swap/app_val" "swap_val=210" "swap_before")

# Swap j <-> k in mid/pion.toml
wf > "$TMP_DIR/swap/mid/pion.toml" <<'EOF'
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
(export PION_CACHE_DIR="$SWAP_CAS"; run_native_and_wasm "$TMP_DIR/swap/app_val" "swap_val=120" "swap_after")
echo "8. Upstream alias swap CAS invalidation (check + native + wasm32) -> OK"

# ============================================================================
# 9. Cold/hot `E_DUPLICATE_C_SYMBOL` consistency when dep changes extern decl -> def
# ============================================================================
CDUP_HOT_CAS="$TMP_DIR/cdup_hot_cas"
mkdir -p "$CDUP_HOT_CAS" "$TMP_DIR/c_hot/lib1/src" "$TMP_DIR/c_hot/lib2/src" "$TMP_DIR/c_hot/app/src"
wf > "$TMP_DIR/c_hot/lib1/pion.toml" <<'EOF'
[package]
name = "clib"
version = "0.1.0"
EOF
wf > "$TMP_DIR/c_hot/lib1/src/lib.pion" <<'EOF'
pub extern "C" fn exp1() -> Int = "hot_shared_c_sym" {
  1
}
EOF
wf > "$TMP_DIR/c_hot/lib2/pion.toml" <<'EOF'
[package]
name = "clib"
version = "0.2.0"
EOF
wf > "$TMP_DIR/c_hot/lib2/src/lib.pion" <<'EOF'
pub extern "C" fn exp2() -> Int = "hot_shared_c_sym"
EOF
wf > "$TMP_DIR/c_hot/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
c1 = { package = "clib", path = "../lib1" }
c2 = { package = "clib", path = "../lib2" }
EOF
wf > "$TMP_DIR/c_hot/app/src/main.pion" <<'EOF'
import "c1"
import "c2"

pub fn main() -> Int {
  unsafe { c1::exp1() + c2::exp2() }
}
EOF

# Warm CAS when lib2 is only a declaration (no body) -> check passes
PION_CACHE_DIR="$CDUP_HOT_CAS" "$PIONC" check --json "$TMP_DIR/c_hot/app" | grep -q '"ok":true'

# Now turn lib2's declaration into a definition -> BOTH hot CAS and cold CAS must fail with E_DUPLICATE_C_SYMBOL
wf > "$TMP_DIR/c_hot/lib2/src/lib.pion" <<'EOF'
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
wf > "$GIT_URL1/pkg/pion.toml" <<'EOF'
[package]
name = "boxpkg"
version = "0.1.0"
EOF
wf > "$GIT_URL1/pkg/src/lib.pion" <<'EOF'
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
git_fixture_init "$GIT_URL1"
git -C "$GIT_URL1" config user.email "test@pion.dev"
git -C "$GIT_URL1" config user.name "Pion Test"
git -C "$GIT_URL1" add .
git -C "$GIT_URL1" commit -q -m "init"
git -C "$GIT_URL1" tag v1
cp -R "$GIT_URL1" "$GIT_URL2"

for order in ab ba; do
  mkdir -p "$TMP_DIR/dfs_git_$order/src"
  if [ "$order" = "ab" ]; then
    wf > "$TMP_DIR/dfs_git_$order/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
g1 = { package = "boxpkg", git = "file://$GIT_URL1", tag = "v1", subdir = "pkg" }
g2 = { package = "boxpkg", git = "file://$GIT_URL2", tag = "v1", subdir = "pkg" }
EOF
  else
    wf > "$TMP_DIR/dfs_git_$order/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
g2 = { package = "boxpkg", git = "file://$GIT_URL2", tag = "v1", subdir = "pkg" }
g1 = { package = "boxpkg", git = "file://$GIT_URL1", tag = "v1", subdir = "pkg" }
EOF
  fi
  wf > "$TMP_DIR/dfs_git_$order/src/main.pion" <<'EOF'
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
wf > "$TMP_DIR/sym_dedup/real_pkg/pion.toml" <<'EOF'
[package]
name = "json"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sym_dedup/real_pkg/src/lib.pion" <<'EOF'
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
wf > "$TMP_DIR/sym_dedup/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
j_real = { package = "json", path = "../real_pkg" }
j_link = { package = "json", path = "../link_pkg" }
EOF
wf > "$TMP_DIR/sym_dedup/app/src/main.pion" <<'EOF'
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
# A dependency with a name of its own keeps it as its Lean module name.
LEAN_ALGOS_OUT="$TMP_DIR/lean_algos_out"
ALGOS_JSON="$("$PIONC" extract-lean --json --out "$LEAN_ALGOS_OUT" "$ROOT_DIR/tests/lean/algos")"
if ! printf '%s' "$ALGOS_JSON" | grep -q '"name":"vlib"' || [ ! -f "$LEAN_ALGOS_OUT/Px/Vlib.lean" ]; then
  echo "FAIL: extract-lean on tests/lean/algos must emit Px/Vlib.lean! json=$ALGOS_JSON" >&2
  exit 1
fi
# Two packages of one name, and names whose module names are equal (`my_pkg` / `my__pkg`)
# or differ in case alone (`mypkg`), get modules of their own.
lean_pkg() { # <dir> <name> <function> <summand>
  mkdir -p "$TMP_DIR/lean_col/$1/src"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$2" > "$TMP_DIR/lean_col/$1/pion.toml"
  printf 'pub fn %s(x : Int) -> Int { x + %s }\n' "$3" "$4" > "$TMP_DIR/lean_col/$1/src/lib.pion"
}
lean_pkg j1 json f 1
lean_pkg j2 json f 2
lean_pkg p1 my_pkg f1 3
lean_pkg p2 my__pkg f2 4
lean_pkg p3 mypkg f3 5
mkdir -p "$TMP_DIR/lean_col/app/src"
wf > "$TMP_DIR/lean_col/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
ja = { package = "json", path = "../j1" }
jb = { package = "json", path = "../j2" }
my_pkg = { path = "../p1" }
my__pkg = { path = "../p2" }
mypkg = { path = "../p3" }
EOF
wf > "$TMP_DIR/lean_col/app/src/lib.pion" <<'EOF'
import "ja"
import "jb"
import "my_pkg"
import "my__pkg"
import "mypkg"

pub fn sum(x : Int) -> Int {
  ja::f(x) + jb::f(x) + my_pkg::f1(x) + my__pkg::f2(x) + mypkg::f3(x)
}
EOF
COL_JSON="$("$PIONC" extract-lean --json --out "$TMP_DIR/lean_col_out" "$TMP_DIR/lean_col/app")"
python3 -S - "$TMP_DIR/lean_col_out" "$COL_JSON" <<'PYEOF'
import json, pathlib, re, sys
px, d = pathlib.Path(sys.argv[1]) / "Px", json.loads(sys.argv[2])
assert d["ok"] and len(d["packages"]) == 6, d
mods = re.findall(r"^import Px\.(\w+)$", (px / "App.lean").read_text(), re.M)
assert len(mods) == 5 == len({m.lower() for m in mods}) and all((px / (m + ".lean")).is_file() for m in mods), mods
PYEOF
# `--only` means by a package what `--pkg` does, whatever the module is called and with or without `--pkg`.
python3 -S - "$PIONC" "$TMP_DIR/lean_col/app" "$TMP_DIR/lean_col_only" "$COL_JSON" <<'PYEOF'
import json, pathlib, subprocess, sys
pionc, app, out, d = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3]), json.loads(sys.argv[4])
def run(*opts):
    subprocess.run(["rm", "-rf", str(out)], check=True)
    r = subprocess.run([pionc, "extract-lean", "--json", "--out", str(out), *opts, app], capture_output=True, text=True)
    defs = [l.split()[1] for f in out.glob("Px/*/M*.lean") for l in f.read_text().splitlines() if l.startswith("def ") and "codes" not in l]
    return r.returncode, defs, r.stdout + r.stderr
ids = sorted(p["name"] for p in d["packages"] if p["name"].startswith("json"))
assert len(ids) == 2, d
for pkg, fn in [("my_pkg", "f1"), ("my__pkg", "f2"), ("mypkg", "f3"), (ids[0], "f"), (ids[1], "f")]:
    for more in [], ["--pkg", pkg], ["--pkg", "app"]:
        rc, defs, text = run("--only", f"{pkg}::{fn}", *more)
        assert rc == 0 and len(defs) == 1 and defs[0].endswith("." + fn), (pkg, more, defs, text)
for more in [], ["--pkg", ids[0]], ["--pkg", "app"]:
    rc, _, text = run("--only", "json::f", *more)
    assert rc == 1 and not out.exists() and all(i in text for i in ids) and "ambiguous" in text, (more, text)
rc, _, text = run("--only", "mypkg::f3", "--pkg", "my_pkg")
assert rc == 1 and not out.exists() and "mypkg::f3" in text, text
rc, _, text = run("--only", "my_pkg::none")
assert rc == 1 and "`my_pkg::none`" in text, text
PYEOF
# `--only` leaves out what the named functions do not reach, also of the constants made at the start.
lean_pkg only tables use_a 0
cat > "$TMP_DIR/lean_col/only/src/lib.pion" <<'EOF'
let A : Array[Int] = [1, 2]
let B : Array[Int] = [3, 4]
pub fn use_a() -> Int { A[0] }
pub fn use_b() -> Int { B[0] }
EOF
"$PIONC" extract-lean --only tables::use_a --out "$TMP_DIR/lean_only" "$TMP_DIR/lean_col/only"
if ! grep -q 'initCell Px.tables.A ' "$TMP_DIR/lean_only/Px/Tables.lean" ||
  grep -rq 'Px.tables.B\|use_b' "$TMP_DIR/lean_only"; then
  echo "FAIL: extract-lean --only keeps what tables::use_a does not reach" >&2
  exit 1
fi
# What C may call comes along with a function that calls C, not with one that only compares pointers.
lean_pkg cbs cbs none 0
cat > "$TMP_DIR/lean_col/cbs/src/lib.pion" <<'EOF'
unsafe extern "C" fn poke() -> Unit = "cbs_poke"
extern "C" fn on_poke() -> Unit = "cbs_on_poke" { () }
pub unsafe fn same(p : Ptr, q : Ptr) -> Bool { physical_equal(p, q) }
pub fn run() -> Unit { unsafe { poke() } }
EOF
for f in same run; do "$PIONC" extract-lean --only cbs::$f --out "$TMP_DIR/lean_cbs_$f" "$TMP_DIR/lean_col/cbs" > /dev/null; done
if grep -rq 'on_poke' "$TMP_DIR/lean_cbs_same/Px" || ! grep -rq 'on_poke' "$TMP_DIR/lean_cbs_run/Px"; then
  echo "FAIL: --only should keep on_poke for cbs::run and leave it out for cbs::same" >&2
  exit 1
fi
# A trait is meant by its last name: the built-in `Eq`, and one that another package calls so.
lean_pkg eqs eqs none 0
echo 'pub trait Eq { fn equal(self : Self, b : Self) -> Bool }' > "$TMP_DIR/lean_col/eqs/src/lib.pion"
lean_pkg eqapp eqapp none 0
printf '\n[dependencies]\neqs = { path = "../eqs" }\n' >> "$TMP_DIR/lean_col/eqapp/pion.toml"
cat > "$TMP_DIR/lean_col/eqapp/src/lib.pion" <<'EOF'
import "eqs"
pub struct Foo { i : Int }
impl Eq for Foo { fn equal(a : Foo, b : Foo) -> Bool { a.i == b.i } }
impl eqs::Eq for Foo { fn equal(self : Foo, b : Foo) -> Bool { self.i > b.i } }
pub fn other() -> Int { 1 }
EOF
"$PIONC" extract-lean --only eqapp::Eq::Foo::equal --out "$TMP_DIR/lean_eq" "$TMP_DIR/lean_col/eqapp" > /dev/null
if [ "$(grep -c '^def Px.eqapp.*»[.]equal (' "$TMP_DIR/lean_eq/Px/Eqapp/M0.lean")" != 2 ] || grep -q 'other' "$TMP_DIR/lean_eq/Px/Eqapp/M0.lean"; then
  echo "FAIL: --only eqapp::Eq::Foo::equal should keep both implementations and nothing else" >&2
  exit 1
fi
# A smaller run into the same directory leaves no module of the larger one, and every file of others.
LEAN_AGAIN="$TMP_DIR/lean_again"
lean_pkg againapp againapp none 0
printf '\n[dependencies]\nheap_cases = { path = "%s" }\n' "$ROOT_DIR/tests/lean/heap/heap_cases" >> "$TMP_DIR/lean_col/againapp/pion.toml"
cat > "$TMP_DIR/lean_col/againapp/src/lib.pion" <<'EOF'
import "heap_cases"
pub fn focus() -> String { heap_cases::c_long_tables() }
EOF
lean_again() { "$PIONC" extract-lean --pkg againapp "$@" --out "$LEAN_AGAIN" "$TMP_DIR/lean_col/againapp" > /dev/null; }
lean_again_has() {
  if [ "$(ls "$LEAN_AGAIN/Px/HeapCases" | LC_ALL=C sort | tr '\n' ' ')" != "$2" ]; then
    echo "FAIL: extract-lean $1: $(ls "$LEAN_AGAIN/Px/HeapCases")" >&2
    exit 1
  fi
}
mkdir -p "$LEAN_AGAIN/Px/HeapCases"
printf '/- It would look like this.\ndef Px.heap_cases.\302\253codes 99\302\273 : List Nat :=\n  []\n-/\n' > "$LEAN_AGAIN/Px/HeapCases/M99.lean"
for f in Mine M0001 M+1 M98; do echo 'def mine : Bool := true' > "$LEAN_AGAIN/Px/HeapCases/$f.lean"; done
lean_again --only againapp::focus
lean_again_has "removed a file it did not write" "M+1.lean M0.lean M0001.lean M98.lean M99.lean Mine.lean "
lean_again
[ -f "$LEAN_AGAIN/Px/HeapCases/M1.lean" ] || { echo "FAIL: heap_cases should have more than one module" >&2; exit 1; }
LEAN_LARGE=$(ls "$LEAN_AGAIN/Px/HeapCases" | LC_ALL=C sort | tr '\n' ' ')
# One that cannot write the second package leaves the modules of the first, which the old second one imports.
mv "$LEAN_AGAIN/Pt/Againapp.lean" "$LEAN_AGAIN/keep"
mkdir "$LEAN_AGAIN/Pt/Againapp.lean"
if lean_again --only againapp::focus 2> /dev/null; then echo "FAIL: extract-lean that cannot write should fail" >&2; exit 1; fi
lean_again_has "that cannot write removed a module" "$LEAN_LARGE"
rmdir "$LEAN_AGAIN/Pt/Againapp.lean"
mv "$LEAN_AGAIN/keep" "$LEAN_AGAIN/Pt/Againapp.lean"
lean_again --only againapp::focus
lean_again_has "kept modules of an earlier run or removed files of others" "M+1.lean M0.lean M0001.lean M98.lean M99.lean Mine.lean "
# What somebody added to a module is not removed with it.
lean_again
printf '\ntheorem mine : 1 + 1 = 2 := rfl\n' >> "$LEAN_AGAIN/Px/HeapCases/M1.lean"
lean_again --only againapp::focus
lean_again_has "removed a module with somebody's theorem" "M+1.lean M0.lean M0001.lean M1.lean M98.lean M99.lean Mine.lean "
echo "13. extract-lean --pkg unique resolution, ambiguity error & clean Vlib / disambiguated modules, --only -> OK"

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
wf > "$GIT_SYM1/model/pion.toml" <<'EOF'
[package]
name = "model"
version = "0.1.0"
EOF
wf > "$GIT_SYM1/model/src/lib.pion" <<'EOF'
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
wf > "$GIT_SYM1/api/pion.toml" <<'EOF'
[package]
name = "api"
version = "0.1.0"

[dependencies]
model = { path = "../model" }
EOF
wf > "$GIT_SYM1/api/src/lib.pion" <<'EOF'
import "model"

pub fn make_tok(n : Int) -> model::Token {
  model::mk(n)
}

pub fn read_tok(t : model::Token) -> Int {
  model::rd(t)
}
EOF
git_fixture_init "$GIT_SYM1"
git -C "$GIT_SYM1" config user.email "test@pion.dev"
git -C "$GIT_SYM1" config user.name "Pion Test"
git -C "$GIT_SYM1" add .
git -C "$GIT_SYM1" commit -q -m "init"
git -C "$GIT_SYM1" tag v1
cp -R "$GIT_SYM1" "$GIT_SYM2"

# (a) Cross-origin: two distinct Git URLs with same commit + relative ../model -> E_TYPE_MISMATCH
mkdir -p "$TMP_DIR/sym_git_cross/src"
wf > "$TMP_DIR/sym_git_cross/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
a1 = { package = "api", git = "file://$GIT_SYM1", tag = "v1", subdir = "api" }
a2 = { package = "api", git = "file://$GIT_SYM2", tag = "v1", subdir = "api" }
EOF
wf > "$TMP_DIR/sym_git_cross/src/main.pion" <<'EOF'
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
NON_GIT_EXT="$(printf '%s' "$SYM_FETCH_JSON" | python3 -S -c 'import json,sys; d=json.load(sys.stdin); bad=[p for p in d["packages"] if p["name"] in ("api","model") and p["source"] != "git"]; print(len(bad))')"
if [ "$NON_GIT_EXT" != "0" ]; then
  echo "FAIL: symlinked PION_CACHE_DIR misclassified git pkgs as path! fetch=$SYM_FETCH_JSON" >&2
  exit 1
fi

# (b) Same-origin dual-alias: two aliases to GIT_SYM1 -> types compatible!
mkdir -p "$TMP_DIR/sym_git_same/src"
wf > "$TMP_DIR/sym_git_same/pion.toml" <<EOF
[package]
name = "app"
version = "0.1.0"

[dependencies]
a1 = { package = "api", git = "file://$GIT_SYM1", tag = "v1", subdir = "api" }
a2 = { package = "api", git = "file://$GIT_SYM1", tag = "v1", subdir = "api" }
EOF
wf > "$TMP_DIR/sym_git_same/src/main.pion" <<'EOF'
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
# 22. W_DUPLICATE_PACKAGE: one package name loaded from several sources (a git
#     tag reached through a library + a local `path` copy at the root, and two
#     `path` copies of another package) is a `warnings` entry of `check`,
#     `check --server` (check + reload responses) and `lint`, never an error;
#     one entry per name in byte order with sorted host-path-free `sources`.
#     Same-source diamonds (section 1) keep the output byte-identical.
# ============================================================================
DUPW="$TMP_DIR/dupw"
mkdir -p "$DUPW/repo/pkgs/json/src" "$DUPW/vendor/json/src" "$DUPW/vendor/zeta/src" \
         "$DUPW/vendor2/zeta/src" "$DUPW/lib_a/src" "$DUPW/app/src"
printf '[package]\nname = "json"\nversion = "0.1.0"\n' > "$DUPW/repo/pkgs/json/pion.toml"
echo 'pub fn ver() -> Int { 10 }' > "$DUPW/repo/pkgs/json/src/lib.pion"
git_fixture_init "$DUPW/repo"
git -C "$DUPW/repo" add .
git -C "$DUPW/repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q -m v1
git -C "$DUPW/repo" tag v1
DUPW_REV12="$(git -C "$DUPW/repo" rev-parse HEAD | cut -c1-12)"
cp "$DUPW/repo/pkgs/json/pion.toml" "$DUPW/vendor/json/pion.toml"
echo 'pub fn ver() -> Int { 20 }' > "$DUPW/vendor/json/src/lib.pion"
for z in vendor vendor2; do
  printf '[package]\nname = "zeta"\nversion = "0.1.0"\n' > "$DUPW/$z/zeta/pion.toml"
  echo 'pub fn z() -> Int { 1 }' > "$DUPW/$z/zeta/src/lib.pion"
done
wf > "$DUPW/lib_a/pion.toml" <<EOF
[package]
name = "lib_a"
version = "0.1.0"

[dependencies]
json = { git = "file://$DUPW/repo", tag = "v1", subdir = "pkgs/json" }
zeta = { path = "../vendor2/zeta" }
EOF
printf 'import "json"\nimport "zeta"\n\npub fn a() -> Int {\n  json::ver() + zeta::z()\n}\n' > "$DUPW/lib_a/src/lib.pion"
wf > "$DUPW/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
zeta = { path = "../vendor/zeta" }
lib_a = { path = "../lib_a" }
json = { path = "../vendor/json" }
EOF
printf 'import "lib_a"\nimport "json"\nimport "zeta"\n\npub fn main() -> Int {\n  lib_a::a() + json::ver() + zeta::z() - 32\n}\n' > "$DUPW/app/src/main.pion"
# Every check / lint JSON document must carry exactly these two warnings.
dupw_assert() {
  printf '%s' "$1" | python3 -S -c '
import json, sys
rev, label, root = sys.argv[1], sys.argv[2], sys.argv[3]
doc = json.loads(sys.stdin.read())
def fail(msg):
    sys.stderr.write("FAIL: W_DUPLICATE_PACKAGE (%s): %s\n" % (label, msg))
    sys.exit(1)
if doc.get("ok") is not True or doc.get("diagnostics") != []:
    fail("ok/diagnostics changed: %r" % doc)
ws = doc.get("warnings")
if not isinstance(ws, list) or [w.get("code") for w in ws] != ["W_DUPLICATE_PACKAGE"] * 2:
    fail("expected two W_DUPLICATE_PACKAGE warnings: %r" % ws)
if [w["package"] for w in ws] != ["json", "zeta"]:
    fail("not in package-name order: %r" % ws)
want = [["git file://%s/repo@%s (subdir pkgs/json)" % (root, rev), "path ../vendor/json"],
        ["path ../vendor/zeta", "path ../vendor2/zeta"]]
if [w["sources"] for w in ws] != want:
    fail("sources %r != %r" % ([w["sources"] for w in ws], want))
if [w["paths"] for w in ws] != [["app -> lib_a -> json", "app -> json"],
                                ["app -> zeta", "app -> lib_a -> zeta"]]:
    fail("misaligned paths: %r" % ws)
for w in ws:
    if set(w) != {"code", "package", "sources", "paths", "message", "fixit"}:
        fail("unexpected keys %r" % sorted(w))
    if "from 2 different sources" not in w["message"] or "from the same source" not in w["fixit"] or "`%s`" % w["package"] not in w["fixit"]:
        fail("message/fixit: %r" % w)
    if "loaded from %d different sources" % len(w["sources"]) not in w["message"]:
        fail("copy count != len(sources): %r" % w)
' "$DUPW_REV12" "$2" "$DUPW"
}
dupw_assert "$("$PIONC" check --json "$DUPW/app")" "check --json"
# `check` prints the same JSON document without --json (exit 0 under set -e).
dupw_assert "$("$PIONC" check "$DUPW/app")" "check"
dupw_assert "$("$PIONC" lint --json "$DUPW/app")" "lint --json"
# Not a compile error: the build links both copies and runs.
"$PIONC" build -o "$TMP_DIR/dupw_bin" "$DUPW/app"
"$TMP_DIR/dupw_bin" || { echo "FAIL: W_DUPLICATE_PACKAGE app exited non-zero" >&2; exit 1; }
DUPW_SRV="$(printf '{"id":1}\n{"id":2,"reload":true}\n{"id":3,"quit":true}\n' | "$PIONC" check --server "$DUPW/app")"
dupw_assert "$(printf '%s\n' "$DUPW_SRV" | sed -n 1p | sed 's/^{"id":1,/{/')" "check --server check"
dupw_assert "$(printf '%s\n' "$DUPW_SRV" | sed -n 2p | sed 's/^{"id":2,/{/; s/"reloaded":true,//')" "check --server reload"
# Same source under two aliases (the section 1 diamond): no `warnings` field at all.
DIA_CHK="$("$PIONC" check --json "$TMP_DIR/diamond/app")"
[ "$DIA_CHK" = '{"ok":true,"diagnostics":[]}' ] || { echo "FAIL: diamond check output changed: $DIA_CHK" >&2; exit 1; }
DIA_LINT="$("$PIONC" lint --json "$TMP_DIR/diamond/app")"
[ "$DIA_LINT" = '{"ok":true,"diagnostics":[]}' ] || { echo "FAIL: diamond lint output changed: $DIA_LINT" >&2; exit 1; }
DIA_SRV="$(printf '{"id":1}\n{"id":2,"quit":true}\n' | "$PIONC" check --server "$TMP_DIR/diamond/app" | sed -n 1p)"
[ "$DIA_SRV" = '{"id":1,"ok":true,"diagnostics":[]}' ] || { echo "FAIL: diamond check --server output changed: $DIA_SRV" >&2; exit 1; }
echo "22. W_DUPLICATE_PACKAGE in check/check --server/lint (git+path, path+path), same-source diamond silent -> OK"

# ============================================================================
# 23. W_DUPLICATE_PACKAGE is judged per checked package: a name is reported
#     only when the dependency closure of one checked package (the packages
#     `check` selects, every package for `lint`, the `--package` root for
#     `check --server`) holds two copies. Workspace members that each use their
#     own copy and never meet are silent; `sources` keep `|` in path locators
#     and the message's count equals `sources`' length.
# ============================================================================
DWS="$TMP_DIR/dupws"
dws_pkg() { # dir name deps-lines body
  mkdir -p "$1/src"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\n%s\n' "$2" "$3" > "$1/pion.toml"
  printf '%s\n' "$4" > "$1/src/lib.pion"
}
dws_pkg "$DWS/one/v1/json" json "" 'pub fn ver() -> Int { 1 }'
dws_pkg "$DWS/one/v2/json" json "" 'pub fn ver() -> Int { 2 }'
dws_pkg "$DWS/one/ma" ma 'json = { path = "../v1/json" }' 'import "json"
pub fn a() -> Int { json::ver() }'
dws_pkg "$DWS/one/mb" mb 'json = { path = "../v2/json" }' 'import "json"
pub fn b() -> Int { json::ver() }'
printf '[workspace]\nmembers = ["ma", "mb"]\n' > "$DWS/one/pion.toml"
# (a) Two members with their own copy, never in one closure: silent everywhere.
DWS_CLEAN='{"ok":true,"diagnostics":[]}'
dws_silent() { # label output
  [ "$2" = "$DWS_CLEAN" ] || { echo "FAIL: W_DUPLICATE_PACKAGE false positive ($1): $2" >&2; exit 1; }
}
dws_silent "disjoint members: check" "$("$PIONC" check --json "$DWS/one")"
dws_silent "disjoint members: check --package ma" "$("$PIONC" check --json --package ma "$DWS/one")"
dws_silent "disjoint members: check --exclude ma" "$("$PIONC" check --json --exclude ma "$DWS/one")"
dws_silent "disjoint members: lint" "$("$PIONC" lint --json "$DWS/one")"
dws_silent "disjoint members: check --server --package ma" \
  "$(printf '{"id":1}\n{"id":2,"quit":true}\n' | "$PIONC" check --server --package ma "$DWS/one" | sed -n 1p | sed 's/^{"id":1,/{/')"
# (b) A third member depending on both: reported, but not when only an
#     unrelated member is checked.
cp -R "$DWS/one" "$DWS/two"
dws_pkg "$DWS/two/mc" mc 'ma = { path = "../ma" }
mb = { path = "../mb" }' 'import "ma"
import "mb"
pub fn c() -> Int { ma::a() + mb::b() }'
printf '[workspace]\nmembers = ["ma", "mb", "mc"]\n' > "$DWS/two/pion.toml"
dws_warns() { # label output
  printf '%s' "$2" | python3 -S -c '
import json, re, sys
label = sys.argv[1]
doc = json.loads(sys.stdin.read())
ws = doc.get("warnings") or []
want = ["path v1/json", "path v2/json"]
if doc.get("ok") is not True or [(w["code"], w["package"], w["sources"]) for w in ws] != [("W_DUPLICATE_PACKAGE", "json", want)]:
    sys.stderr.write("FAIL: W_DUPLICATE_PACKAGE (%s): %r\n" % (label, doc)); sys.exit(1)
if label == "own dev copy: lint" and ws[0]["paths"] != ["lib -> json", "lib -> json"]:
    sys.exit("wrong dev path: %r" % ws)
m = re.search(r"loaded from ([0-9]+) different sources", ws[0]["message"])
if not m or int(m.group(1)) != len(ws[0]["sources"]):
    sys.stderr.write("FAIL: W_DUPLICATE_PACKAGE (%s): count != len(sources): %r\n" % (label, ws[0])); sys.exit(1)
' "$1"
}
dws_warns "closure of mc: check" "$("$PIONC" check --json "$DWS/two")"
dws_warns "closure of mc: check --package mc" "$("$PIONC" check --json --package mc "$DWS/two")"
dws_warns "closure of mc: lint" "$("$PIONC" lint --json "$DWS/two")"
dws_warns "closure of mc: check --server --package mc" \
  "$(printf '{"id":1}\n{"id":2,"quit":true}\n' | "$PIONC" check --server --package mc "$DWS/two" | sed -n 1p | sed 's/^{"id":1,/{/')"
dws_silent "unrelated member: check --package ma" "$("$PIONC" check --json --package ma "$DWS/two")"
dws_silent "unrelated member: check --exclude mc" "$("$PIONC" check --json --exclude mc "$DWS/two")"
# The fix-it works: once every dependent takes json from the same `path`,
# the warning is gone (byte-identical clean output).
cp -R "$DWS/two" "$DWS/twofix"
sed 's|\.\./v2/json|../v1/json|' "$DWS/two/mb/pion.toml" > "$DWS/twofix/mb/pion.toml"
dws_silent "fix-it applied: check" "$("$PIONC" check --json "$DWS/twofix")"
dws_silent "fix-it applied: lint" "$("$PIONC" lint --json "$DWS/twofix")"
dws_silent "unrelated member: check --server --package ma" \
  "$(printf '{"id":1}\n{"id":2,"quit":true}\n' | "$PIONC" check --server --package ma "$DWS/two" | sed -n 1p | sed 's/^{"id":1,/{/')"
# (c) A library member with one copy and an app member bringing the second.
mkdir -p "$DWS/three"
cp -R "$DWS/one/v1" "$DWS/one/v2" "$DWS/three/"
dws_pkg "$DWS/three/lib" lib 'json = { path = "../v1/json" }' 'import "json"
pub fn l() -> Int { json::ver() }'
dws_pkg "$DWS/three/app" app 'lib = { path = "../lib" }
json = { path = "../v2/json" }' 'import "lib"
import "json"
pub fn x() -> Int { lib::l() + json::ver() }'
printf '[workspace]\nmembers = ["lib", "app"]\n' > "$DWS/three/pion.toml"
dws_warns "lib + app: check" "$("$PIONC" check --json "$DWS/three")"
dws_warns "lib + app: check --package app" "$("$PIONC" check --json --package app "$DWS/three")"
dws_warns "lib + app: lint" "$("$PIONC" lint --json "$DWS/three")"
dws_silent "lib + app: check --package lib" "$("$PIONC" check --json --package lib "$DWS/three")"
# (d) A `|` in a path locator survives in `sources` (skipped where the file
#     system cannot hold such a directory name).
if mkdir -p "$DWS/pipe/v|1" 2>/dev/null; then
  dws_pkg "$DWS/pipe/v|1/json" json "" 'pub fn ver() -> Int { 1 }'
  dws_pkg "$DWS/pipe/v2/json" json "" 'pub fn ver() -> Int { 2 }'
  dws_pkg "$DWS/pipe/app" app 'json = { path = "../v|1/json" }
j2 = { package = "json", path = "../v2/json" }' 'import "json"
import "j2"
pub fn main() -> Int { json::ver() + j2::ver() - 3 }'
  PIPE_OUT="$("$PIONC" check --json "$DWS/pipe/app")"
  printf '%s' "$PIPE_OUT" | python3 -S -c '
import json, re, sys
ws = json.loads(sys.stdin.read()).get("warnings") or []
ok = len(ws) == 1 and ws[0]["sources"] == ["path ../v2/json", "path ../v|1/json"]
m = re.search(r"loaded from ([0-9]+) different sources", ws[0]["message"]) if ws else None
if not ok or not m or int(m.group(1)) != len(ws[0]["sources"]):
    sys.stderr.write("FAIL: W_DUPLICATE_PACKAGE `|` locator: %r\n" % ws); sys.exit(1)
'
  echo "23d. path locator with \`|\` kept whole in sources -> OK"
else
  echo "23d. skipped: cannot create a directory named with \`|\` here"
fi
# (e) A dependency's [dev-dependencies] never reach its dependents' builds:
#     app -> lib, app uses v1/json, lib's dev-dependency is v2/json (only for
#     lib's own tests). The copies never meet: silent for check and lint.
mkdir -p "$DWS/dev"
cp -R "$DWS/one/v1" "$DWS/one/v2" "$DWS/dev/"
dws_pkg "$DWS/dev/lib" lib '' 'pub fn l() -> Int { 3 }'
printf '\n[dev-dependencies]\njson = { path = "../v2/json" }\n' >> "$DWS/dev/lib/pion.toml"
dws_pkg "$DWS/dev/app" app 'lib = { path = "../lib" }
json = { path = "../v1/json" }' 'import "lib"
import "json"
pub fn x() -> Int { lib::l() + json::ver() }'
printf '[workspace]\nmembers = ["lib", "app"]\n' > "$DWS/dev/pion.toml"
dws_silent "dev-dependency of a dependency: check" "$("$PIONC" check --json "$DWS/dev")"
dws_silent "dev-dependency of a dependency: lint" "$("$PIONC" lint --json "$DWS/dev")"
dws_silent "dev-dependency of a dependency: lint app" "$("$PIONC" lint --json "$DWS/dev/app")"
dws_silent "dev-dependency of a dependency: lint lib" "$("$PIONC" lint --json "$DWS/dev/lib")"
# (f) A package's own production and dev copies meet in its test build: lint
#     warns, check (production only) does not.
mkdir -p "$DWS/devown"
cp -R "$DWS/one/v1" "$DWS/one/v2" "$DWS/devown/"
dws_pkg "$DWS/devown/lib" lib 'json = { path = "../v1/json" }' 'import "json"
pub fn l() -> Int { json::ver() }'
printf '\n[dev-dependencies]\nj2 = { package = "json", path = "../v2/json" }\n' >> "$DWS/devown/lib/pion.toml"
printf '[workspace]\nmembers = ["lib"]\n' > "$DWS/devown/pion.toml"
dws_warns "own dev copy: lint" "$("$PIONC" lint --json "$DWS/devown")"
dws_silent "own dev copy: check" "$("$PIONC" check --json "$DWS/devown")"
echo "23. W_DUPLICATE_PACKAGE per checked closure (disjoint members silent; --package/--exclude/lint/--server) -> OK"

# 24. Direct and transitive copies, then equal-depth alternatives within
# one closure and across roots. Plain check and lint also print JSON.
V="$TMP_DIR/via"
dws_pkg "$V/a/view" view '' 'pub fn v() -> Int { 1 }'
dws_pkg "$V/b/view" view '' 'pub fn v() -> Int { 2 }'
dws_pkg "$V/glass" glass 'view = { path = "../b/view" }' 'import "view"
pub fn g() -> Int { view::v() }'
dws_pkg "$V/app" app 'view = { path = "../a/view" }
glass = { path = "../glass" }' 'import "view"
import "glass"
pub fn a() -> Int { view::v() + glass::g() }'
printf '[workspace]\nmembers = ["app"]\n' > "$V/pion.toml"
via_assert() {
  printf '%s' "$1" | python3 -S -c '
import json, sys
doc = json.load(sys.stdin)
w, = doc["warnings"]
sources = ["path a/view", "path b/view"]
paths = sys.argv[1:]
via = "via: " + "; ".join("%s (%s)" % pair for pair in zip(paths, sources))
if not (doc["ok"] and w["code"] == "W_DUPLICATE_PACKAGE" and w["package"] == "view"
        and w["sources"] == sources and w["paths"] == paths and w["message"].endswith(via)):
    sys.exit("wrong dependency chains: %r" % doc)
' "$2" "$3"
}
for cmd in check lint; do
  via_assert "$("$PIONC" "$cmd" --json "$V")" "app -> view" "app -> glass -> view"
  via_assert "$("$PIONC" "$cmd" "$V")" "app -> view" "app -> glass -> view"
done
sed 's|../b/view|../a/view|' "$V/glass/pion.toml" > "$V/fixed"
mv "$V/fixed" "$V/glass/pion.toml"
dws_silent "aligned view: check" "$("$PIONC" check --json "$V")"
dws_silent "aligned view: lint" "$("$PIONC" lint --json "$V")"
for lib in glass frame; do
  dws_pkg "$V/$lib" "$lib" 'view = { path = "../b/view" }' 'import "view"
pub fn g() -> Int { view::v() }'
done
for root in app aaa; do
  dws_pkg "$V/$root" "$root" 'view = { path = "../a/view" }
glass = { path = "../glass" }
frame = { path = "../frame" }' 'import "view"
import "glass"
import "frame"
pub fn a() -> Int { view::v() + glass::g() + frame::g() }'
done
printf '[workspace]\nmembers = ["app", "aaa"]\n' > "$V/pion.toml"
via_assert "$("$PIONC" check --json "$V")" "aaa -> view" "aaa -> frame -> view"
via_assert "$("$PIONC" check --json --package app "$V")" "app -> view" "app -> frame -> view"
# Cap the message only. All five sources retain their paths.
for copy in c d e; do
  cp -R "$V/a" "$V/$copy"
  echo "v$copy = { package = \"view\", path = \"../$copy/view\" }" >> "$V/app/pion.toml"
done
"$PIONC" check --json --package app "$V" > "$V/five.json"
python3 -S - "$V/five.json" <<'PYV'
import json, sys
w, = json.load(open(sys.argv[1]))["warnings"]
if (w["sources"] != ["path %s/view" % c for c in "abcde"]
        or w["paths"] != ["app -> view", "app -> frame -> view"] + ["app -> view"] * 3
        or not w["message"].endswith("(path d/view); ... (+1 more)")):
    sys.exit("wrong truncated warning: %r" % w)
PYV
echo "24. Shortest duplicate package chains and root selection -> OK"
  flush_wasm_batch
}

run_groups monorepo_cases alias_lean_dup_cases git_and_lock_cases
echo "PASS: wave_j4b_pkg_alias"
