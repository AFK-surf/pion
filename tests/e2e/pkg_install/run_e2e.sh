#!/bin/sh
# E2E: `pionc install` (SPEC.md §6.1) from a local path, a git URL (tag +
# subdir, with a git dependency of its own) and a local registry; installed
# executables run, reinstalling is idempotent (unchanged bytes are not
# rewritten), --offline reinstalls from the cached rev, --locked follows the
# package's own pion.lock, the shared git checkout is never written, and bad
# arguments fail with stable codes. On Windows (MSYS2) the local-path source
# and the git-free error cases run; git `file://` sources are POSIX-only here.
set -eu
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(cd "$(dirname "$PIONC")" && pwd)/$(basename "$PIONC")" ;;
esac
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pion_install.XXXXXX")"
trap 'chmod -R u+w "$TMP_DIR" 2>/dev/null || true; rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
export PION_GIT_CACHE_DIR="$TMP_DIR/git_cache"
export PION_REGISTRY=off
unset PION_INSTALL_ROOT || true
mkdir -p "$PION_CACHE_DIR"
GIT="git -c user.email=e2e@example.com -c user.name=e2e -c init.defaultBranch=main -c commit.gpgsign=false -c tag.gpgsign=false"
EXE=""
VER_JSON="$("$PIONC" --version --json)"
case "$VER_JSON" in *_win*) EXE=".exe" ;; esac
PKG_TMP_DIR="$TMP_DIR"
git_init() {
  $GIT -C "$1" init -q
  printf '[maintenance]\n\tauto = false\n[gc]\n\tauto = 0\n' >> "$1/.git/config"
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}
url_of() {
  case "$1" in
    /*) echo "file://$1" ;;
    *) echo "file:///$1" ;;
  esac
}

if [ -z "$EXE" ]; then
# A library and a tool that depends on it through git, in one repository.
REPO="$TMP_DIR/repo"
mkdir -p "$REPO/libs/greet" "$REPO/tools/hello"
cat > "$REPO/libs/greet/pion.toml" <<'EOF'
[package]
name = "greet"
version = "1.0.0"
EOF
printf 'pub fn greet(n : String) -> String {\n  "hello " + n\n}\n' > "$REPO/libs/greet/lib.pion"
(cd "$REPO" && git_init "$REPO" && $GIT add -A && $GIT commit -q -m lib && $GIT tag v1)
REPO_URL="$(url_of "$REPO")"
cat > "$REPO/tools/hello/pion.toml" <<EOF
[package]
name = "hello_tool"
version = "0.2.0"

[dependencies]
greet = { git = "$REPO_URL", tag = "v1", subdir = "libs/greet" }
EOF
printf 'import "greet"\n\nfn main(w : World) -> Unit {\n  io_println(w, greet::greet("install"))\n}\n' > "$REPO/tools/hello/main.pion"
(cd "$REPO" && $GIT add -A && $GIT commit -q -m tool && $GIT tag v2)
else
  REPO_URL="https://example.invalid/pion-e2e.git"
fi

# Shared fixtures written before e2e_pair (read-only across halves).
LOCAL="$PKG_TMP_DIR/local_tool"
mkdir -p "$LOCAL"
printf '[package]\nname = "local_tool"\nversion = "0.1.0"\n' > "$LOCAL/pion.toml"
printf 'fn main(w : World) -> Unit {\n  io_println(w, "local ok")\n}\n' > "$LOCAL/main.pion"
REG="$PKG_TMP_DIR/registry"
if [ -z "$EXE" ]; then
  mkdir -p "$REG/index"
  cat > "$REG/index/hello_tool.toml" <<EOF
name = "hello_tool"
version = "0.2.0"
git = "$REPO_URL"
tag = "v2"
subdir = "tools/hello"
EOF
  (cd "$REG" && git_init "$REG" && $GIT add -A && $GIT commit -q -m reg)
fi

sec1_local() {
# 1. Local path, default prefix from PION_INSTALL_ROOT, idempotent.
PFX="$PKG_TMP_DIR/prefix"
# Environment variables reach a native Windows pionc unconverted.
PFX_ENV="$PFX"
[ -z "$EXE" ] || PFX_ENV="$(cygpath -m "$PFX")"
J1="$(PION_INSTALL_ROOT="$PFX_ENV" "$PIONC" install --json "$LOCAL")" || fail "path install: $J1"
printf '%s' "$J1" | python3 -S -c '
import json, os, sys
d = json.load(sys.stdin)
assert d["ok"] and d["action"] == "install" and d["package"] == "local_tool" and d["version"] == "0.1.0", d
assert d["source"] == "path" and d["rev"] == "" and d["changed"] is True and d["bytes"] > 0, d
p = d["path"].replace("\\", "/")
assert os.path.isabs(d["path"]) and p.endswith("/prefix/bin/local_tool" + sys.argv[1]), d
' "$EXE" || fail "path install json: $J1"
[ -f "$PFX/bin/local_tool$EXE" ] || fail "no $PFX/bin/local_tool$EXE"
[ "$("$PFX/bin/local_tool$EXE" | tr -d '\r')" = "local ok" ] || fail "installed path tool output"
PION_INSTALL_ROOT="$PFX_ENV" "$PIONC" install --json "$LOCAL" >/dev/null
J3="$("$PIONC" install --root "$PFX" --json "$LOCAL")"
printf '%s' "$J3" | grep -q '"changed":false' || fail "third install of an unchanged path rewrote the binary: $J3"
ls -a "$PFX/bin" | grep -q '^\.pion-install-' && fail "stage directory left behind"
# --opt=value, --help, and an inherited PION_TARGET (always installs for the host).
"$PIONC" install --root="$PFX" --bin=local_eq --json "$LOCAL" | grep -q '"ok":true' || fail "--root= / --bin= forms"
[ -f "$PFX/bin/local_eq$EXE" ] || fail "--bin=local_eq was not honoured"
"$PIONC" install --help | grep -q '^usage: pionc install' || fail "--help"
"$PIONC" install -h --json | grep -q '"usage":"usage: pionc install' || fail "-h --json"
HOST_T="${VER_JSON#*\"target\":\"}"
HOST_T="${HOST_T%%\"*}"
case "$HOST_T" in amd64_sysv) OTHER_T=arm64 ;; *) OTHER_T=amd64_sysv ;; esac
PION_TARGET="$OTHER_T" "$PIONC" install --root "$PFX" --bin local_envt "$LOCAL" >/dev/null || fail "install with PION_TARGET=$OTHER_T in the environment"
[ "$("$PFX/bin/local_envt$EXE" | tr -d '\r')" = "local ok" ] || fail "PION_TARGET=$OTHER_T leaked into the installed executable"
echo "[PASS] install from a local path (idempotent, --opt=value, --help, host target under PION_TARGET)"
}

sec2_git() {
# 2. Git URL + tag + subdir; the tool's own git dependency resolves too.
# Uses its own prefix so sec1's staging-directory check in $PKG_TMP_DIR/prefix/bin never sees transient stages.
PFX2="$TMP_DIR/prefix2"
export PION_GIT_CACHE_DIR="$TMP_DIR/git_cache"
J4="$("$PIONC" install --root "$PFX2" --json "$REPO_URL" --tag v2 --subdir tools/hello)" || fail "git install: $J4"
printf '%s' "$J4" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] and d["package"] == "hello_tool" and d["version"] == "0.2.0" and d["source"] == "git", d
assert len(d["rev"]) == 40, d
' || fail "git install json: $J4"
[ "$("$PFX2/bin/hello_tool$EXE")" = "hello install" ] || fail "installed git tool output"
"$PIONC" install --root "$PFX2" "$REPO_URL" --tag v2 --subdir tools/hello >/dev/null
J5="$("$PIONC" install --root "$PFX2" --json --offline "$REPO_URL" --tag v2 --subdir tools/hello)" || fail "offline git reinstall: $J5"
printf '%s' "$J5" | grep -q '"changed":false' || fail "offline reinstall rewrote the binary: $J5"
# Keep the recorded install lock but restore only a sparse seal. The
# diagnostic must identify the incomplete checkout, even under --offline.
BAD_CACHE="$TMP_DIR/partial_git"
BAD_CO="$BAD_CACHE/sparse/$(git -C "$REPO" rev-parse v2)"
mkdir -p "$BAD_CO"
BAD_CO_CANON="$(cd "$BAD_CO" && pwd -P)"
printf 'sub:tools/hello\n' > "$BAD_CO.ro"
if err_out=$(PION_GIT_CACHE_DIR="$BAD_CACHE" "$PIONC" install --root "$PFX2" --json --offline "$REPO_URL" --tag v2 --subdir tools/hello 2>&1); then
  fail "offline install with incomplete git cache succeeded"
fi
for want in E_INSTALL_SOURCE "incomplete local git checkout $BAD_CO_CANON" 'missing tools/hello/pion.toml' 'from PION_GIT_CACHE_DIR' '--offline prevents fetching'; do
  printf '%s' "$err_out" | grep -qF -- "$want" || fail "missing $want in: $err_out"
done
case "$err_out" in *install_target*|*"has not been installed"*) fail "wrong source diagnostic: $err_out";; esac
if find "$PION_GIT_CACHE_DIR" -name pion.lock | grep -q .; then
  fail "install wrote pion.lock into the shared git checkout"
fi
# --locked: the tool has no committed pion.lock, so its git dependency is unlocked.
if "$PIONC" install --root "$PFX2" --locked "$REPO_URL" --tag v2 --subdir tools/hello 2>"$TMP_DIR/locked.err"; then
  fail "--locked install without the package's pion.lock succeeded"
fi
grep -q 'E_INSTALL_BUILD' "$TMP_DIR/locked.err" || fail "--locked: $(cat "$TMP_DIR/locked.err")"
grep -q 'not locked in pion.lock' "$TMP_DIR/locked.err" || fail "--locked cause: $(cat "$TMP_DIR/locked.err")"
# Failures after the checkout copy leave no copy behind.
err_out="$("$PIONC" install --root "$PFX2" --bin ../evil --json "$REPO_URL" --tag v2 --subdir tools/hello 2>/dev/null || true)"
printf '%s' "$err_out" | grep -q '"code":"E_INSTALL_USAGE"' || fail "--bin ../evil: $err_out"
if ls -d "$PION_CACHE_DIR"/install/src-* 2>/dev/null | grep -v '\.\(flock\|pion\.lock\)$' | grep -q .; then
  fail "failed install left its checkout copy: $(ls "$PION_CACHE_DIR/install")"
fi
# Symbolic links in a source tree are never followed out of it.
LREPO="$TMP_DIR/linkrepo"
OUTSIDE="$TMP_DIR/outside"
mkdir -p "$LREPO" "$OUTSIDE"
printf 'fn main(w : World) -> Unit {\n  io_println(w, "outside the checkout")\n}\n' > "$OUTSIDE/main.pion"
printf '[package]\nname = "linked_tool"\nversion = "0.1.0"\n' > "$LREPO/pion.toml"
ln -s "$OUTSIDE/main.pion" "$LREPO/main.pion"
(cd "$LREPO" && git_init "$LREPO" && $GIT add -A && $GIT commit -q -m l)
if "$PIONC" install --root "$PFX2" "$(url_of "$LREPO")" >/dev/null 2>&1; then
  fail "install followed a symlink out of the checkout"
fi
[ ! -e "$PFX2/bin/linked_tool" ] || fail "symlinked source produced an executable"
echo "[PASS] install from a git URL (tag + subdir, offline reinstall, --locked, cleanup, no symlink following)"
}

sec3_reg() {
# 3. Registry package name (local registry), --bin rename.
# Runs in pair_b right after sec2_git so it reuses the warm git/build cache for $REPO_URL.
J6="$("$PIONC" install --root "$PFX2" --registry "$REG" --bin hi --json hello_tool)" || fail "registry install: $J6"
printf '%s' "$J6" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] and d["package"] == "hello_tool" and d["source"] == "registry" and len(d["rev"]) == 40, d
assert d["path"].replace("\\", "/").endswith("/bin/hi" + ("" if not d["path"].endswith(".exe") else ".exe")), d
' || fail "registry install json: $J6"
[ "$("$PFX2/bin/hi$EXE")" = "hello install" ] || fail "installed registry tool output"
"$PIONC" install --root "$PFX2" --registry "$REG" --bin hi --offline hello_tool >/dev/null || fail "offline registry reinstall"
echo "[PASS] install from a registry name (--bin, --offline)"
}

sec4_7_batch() {
  _b_pionc="$PIONC"
  _b_pfx="${PFX_ERR:-$PKG_TMP_DIR/prefix_err}"
  mkdir -p "$_b_pfx" "$TMP_DIR/batch_cas/ro" "$TMP_DIR/batch_cas/broken"
  _b_local="$LOCAL"
  _b_tmp="$TMP_DIR"
  _b_pkg_tmp="$PKG_TMP_DIR"
  _b_reg="${REG:-$TMP_DIR/no_reg}"
  _b_broken="${BROKEN:-$TMP_DIR/broken}"
  _b_cas="$TMP_DIR/batch_cas"
  if [ -n "$EXE" ]; then
    _b_pionc="$(cygpath -m "$_b_pionc")"
    _b_pfx="$(cygpath -m "$_b_pfx")"
    _b_local="$(cygpath -m "$_b_local")"
    _b_tmp="$(cygpath -m "$_b_tmp")"
    _b_pkg_tmp="$(cygpath -m "$_b_pkg_tmp")"
    _b_reg="$(cygpath -m "$_b_reg")"
    _b_broken="$(cygpath -m "$_b_broken")"
    _b_cas="$(cygpath -m "$_b_cas")"
  fi
  python3 -S - "$_b_pionc" "$_b_pfx" "$_b_local" "$REPO_URL" "$_b_tmp" "$_b_pkg_tmp" "$_b_reg" "$_b_broken" "$EXE" "$_b_cas" <<'PY' || fail "install classification/error batch failed"
from concurrent.futures import ThreadPoolExecutor
import os, subprocess, sys

pionc, pfx, local, repo_url, tmp_dir, pkg_tmp_dir, reg, broken, exe, batch_cas = sys.argv[1:11]
raw_jobs = os.environ.get("PION_JOBS", "").strip()
if raw_jobs == "1":
    workers = 1
else:
    workers = max(1, min(4, os.cpu_count() or 1))

base_env = dict(os.environ)
ro_env = dict(base_env, GIT_ALLOW_PROTOCOL="file", PION_CACHE_DIR=batch_cas + "/ro")
err_env = dict(base_env, PION_CACHE_DIR=batch_cas + "/ro")
broken_env = dict(base_env, PION_CACHE_DIR=batch_cas + "/broken")

def run_cls(want, args):
    cp = subprocess.run([pionc, "install", "--json", "--offline", "--root", pfx, *args], env=ro_env, capture_output=True, text=True, encoding="utf-8", errors="replace")
    out = cp.stdout
    if want == "usage":
        ok = '"code":"E_INSTALL_USAGE"' in out
    elif want == "path":
        ok = '"code":"E_INSTALL_SOURCE","error":"no such path' in out
    elif want == "git":
        ok = '"code":"E_INSTALL_SOURCE"' in out and "no such path" not in out and "registry" not in out
    elif want == "registry":
        ok = '"code":"E_REGISTRY_DISABLED"' in out
    else:
        ok = False
    if not ok:
        raise AssertionError(f"install {' '.join(args)} -> {out} (want {want})")

def run_err(code, args):
    use_env = broken_env if code == "E_INSTALL_BUILD" else err_env
    cp = subprocess.run([pionc, "install", "--json", *args], env=use_env, capture_output=True, text=True, encoding="utf-8", errors="replace")
    out = cp.stdout
    if f'"code":"{code}"' not in out:
        raise AssertionError(f"install {' '.join(args)} -> {out} (want {code})")

cls_cases = [
    ("usage", ["--path", local, "--git", repo_url]),
    ("usage", ["--path", local, "--git", repo_url, "--tag", "v1"]),
    ("usage", ["--git", repo_url, local]),
    ("usage", ["--path", local, local]),
    ("usage", ["--path", local, "--subdir", "x"]),
    ("usage", ["--tag", "v1", "some_tool"]),
    ("usage", ["--registry", tmp_dir + "/reg", local]),
    ("usage", ["--registry", tmp_dir + "/reg", repo_url]),
    ("usage", ["bad name!"]),
    ("path", ["./does_not_exist"]),
    ("path", ["../does_not_exist"]),
    ("path", [tmp_dir + "/does_not_exist"]),
    ("git", ["alice@git.example.invalid:org/repo"]),
    ("git", ["https://git.example.invalid/org/repo"]),
    ("git", ["does_not_exist.git"]),
    ("registry", ["some_tool"]),
    # Given-or-not is decided by presence, never by an empty value; no option twice.
    ("usage", ["--git", ""]),
    ("usage", ["--path", ""]),
    ("usage", ["--path=", local]),
    ("usage", [""]),
    ("usage", ["--tag", "v1", "--tag", "v2", repo_url]),
    ("usage", ["--root", pfx, local]),
]
err_cases = [
    ("E_INSTALL_USAGE", ["--root", pfx, local, local]),
    ("E_INSTALL_USAGE", ["--root", pfx, "--tag", "v1", local]),
    ("E_INSTALL_USAGE", ["--root", pfx, "--tag", "v1", "--rev", "abc", repo_url]),
    ("E_INSTALL_USAGE", ["--root", pfx, "--bin", "../x", local]),
]
if not exe:
    err_cases.append(("E_INSTALL_SOURCE", ["--root", pfx, "--registry", reg, "no_such_tool"]))
err_cases += [
    ("E_INSTALL_SOURCE", ["--root", pfx, pkg_tmp_dir]),
    ("E_REGISTRY_DISABLED", ["--root", pfx, "some_registry_tool"]),
    ("E_INSTALL_BUILD", ["--root", pfx, broken]),
]

items = [(run_cls, w, a) for w, a in cls_cases] + [(run_err, c, a) for c, a in err_cases]

try:
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futs = [pool.submit(fn, want, args) for fn, want, args in items]
        for f in futs:
            f.result()
except AssertionError as e:
    sys.stderr.write(f"FAIL: {e}\n")
    raise SystemExit(1)
PY
}

if [ -z "$EXE" ]; then
install_locks() {
export PION_GIT_CACHE_DIR="$TMP_DIR/git_cache"
# 5. Lock semantics = `pionc build`'s, on a cold cache: {committed pion.lock,
# none} x {single package, workspace member} x {--locked, --offline, neither},
# then a warm --offline reinstall of each. `--locked` governs only the
# package's own pion.lock (where `pionc build` keeps it: the workspace root
# for a member); the install's own source lookup is never "locked".
mk_lock_repo() {
  # mk_lock_repo <dir> <single|ws> <lock|nolock>
  r="$1"
  mkdir -p "$r"
  if [ "$2" = ws ]; then
    printf '[workspace]\nmembers = ["tools/app"]\n' > "$r/pion.toml"
    app="$r/tools/app"
  else
    app="$r"
  fi
  mkdir -p "$app"
  cat > "$app/pion.toml" <<EOF2
[package]
name = "lk_$2_$3"
version = "0.1.0"

[dependencies]
greet = { git = "$REPO_URL", tag = "v1", subdir = "libs/greet" }
EOF2
  printf 'import "greet"\n\nfn main(w : World) -> Unit {\n  io_println(w, greet::greet("lock"))\n}\n' > "$app/main.pion"
  if [ "$3" = lock ]; then
    "$PIONC" build -o "$TMP_DIR/lk_tmp_bin" "$app" >/dev/null 2>&1 || fail "pre-build for the committed lock of $r"
    rm -f "$TMP_DIR/lk_tmp_bin" "$TMP_DIR/lk_tmp_bin.exe"
    [ -f "$r/pion.lock" ] || fail "no pion.lock at $r after build"
  fi
  (cd "$r" && git_init "$r" && $GIT add -A && $GIT commit -q -m lk && $GIT tag t1)
}
for shape in single ws; do
  for lk in lock nolock; do
    R="$TMP_DIR/lk_${shape}_$lk"
    mk_lock_repo "$R" "$shape" "$lk"
    SUB=""
    [ "$shape" = single ] || SUB="--subdir tools/app"
    for flag in none --locked --offline; do
      CAS="$TMP_DIR/lk_cas_${shape}_${lk}_$flag"
      FL=""
      [ "$flag" = none ] || FL="$flag"
      set +e
      # shellcheck disable=SC2086
      OUT="$(PION_CACHE_DIR="$CAS" PION_GIT_CACHE_DIR="$CAS/git" "$PIONC" install --json --root "$TMP_DIR/lk_pfx" $FL "$(url_of "$R")" --tag t1 $SUB 2>"$TMP_DIR/lk.err")"
      RC=$?
      set -e
      case "$flag:$lk" in
        none:*|--locked:lock) WANT=ok ;;
        --locked:nolock) WANT=E_INSTALL_BUILD ;;
        --offline:*) WANT=E_INSTALL_SOURCE ;;
      esac
      if [ "$WANT" = ok ]; then
        [ "$RC" = 0 ] || fail "cold install $shape/$lk/$flag: $OUT $(cat "$TMP_DIR/lk.err")"
      else
        [ "$RC" = 1 ] && printf '%s' "$OUT" | grep -q "\"code\":\"$WANT\"" || fail "cold install $shape/$lk/$flag: rc=$RC $OUT (want $WANT) $(cat "$TMP_DIR/lk.err")"
        printf '%s' "$OUT" | grep -q 'install_target' && fail "internal name leaked: $OUT"
      fi
    done
    # Warm --offline reinstall (in the cache of the plain install above).
    CAS="$TMP_DIR/lk_cas_${shape}_${lk}_none"
    # shellcheck disable=SC2086
    OUT="$(PION_CACHE_DIR="$CAS" PION_GIT_CACHE_DIR="$CAS/git" "$PIONC" install --json --root "$TMP_DIR/lk_pfx" --offline "$(url_of "$R")" --tag t1 $SUB 2>&1)" ||
      fail "warm --offline reinstall $shape/$lk: $OUT"
    [ "$("$TMP_DIR/lk_pfx/bin/lk_${shape}_$lk")" = "hello lock" ] || fail "installed lk_${shape}_$lk output"
  done
done
echo "[PASS] install lock matrix (cold: committed lock / none x single / workspace member x --locked / --offline / neither; warm --offline)"
}

install_updates() {
# 6. When the source is resolved again: online, always against the remote
# (a branch / the default branch follows new commits; a tag is immutable
# like a git dependency's, --rev exact); --offline reinstalls what the install lock
# recorded; --locked never changes this (it is about the package's own
# pion.lock). One check per cell of source kind x online / offline x --locked.
TR="$TMP_DIR/track"
mkdir -p "$TR"
printf '[package]\nname = "track_tool"\nversion = "0.1.0"\n' > "$TR/pion.toml"
put_ver() {
  printf 'fn main(w : World) -> Unit {\n  io_println(w, "%s")\n}\n' "$1" > "$TR/main.pion"
  (cd "$TR" && $GIT add -A && $GIT commit -q -m "$1")
}
(cd "$TR" && git_init "$TR")
put_ver v1
(cd "$TR" && $GIT tag t1)
V1="$(cd "$TR" && git rev-parse HEAD)"
TR_URL="$(url_of "$TR")"
TPFX="$TMP_DIR/track_pfx"
track() {
  # track <want-output> <want-changed:true|false|any> <args...>
  want="$1"
  wch="$2"
  shift 2
  out="$("$PIONC" install --json --root "$TPFX" --bin track_tool "$@" "$TR_URL" 2>"$TMP_DIR/track.err")" ||
    fail "install $* -> $out $(cat "$TMP_DIR/track.err")"
  got="$("$TPFX/bin/track_tool")"
  [ "$got" = "$want" ] || fail "install $*: runs '$got', want '$want' ($out)"
  case "$wch" in
    any) ;;
    *) printf '%s' "$out" | grep -q "\"changed\":$wch" || fail "install $*: want changed $wch: $out" ;;
  esac
}
for LK in "" --locked; do
  # A fresh install lock per round: distinct --subdir-free sources share
  # one lock key per ref, so each round starts from the same remote state.
  rm -rf "$PION_CACHE_DIR/install"
  # Each round starts from its own git cache too.
  SAVED_GIT_CACHE="$PION_GIT_CACHE_DIR"
  export PION_GIT_CACHE_DIR="$TMP_DIR/git_cache_track${LK}"
  (cd "$TR" && $GIT checkout -q main && $GIT reset -q --hard "$V1" && $GIT tag -f t1 "$V1" >/dev/null)
  for REF in "--branch main" "" "--tag t1" "--rev $V1"; do
    # shellcheck disable=SC2086
    track v1 any $LK $REF
  done
  put_ver v2
  V2="$(cd "$TR" && git rev-parse HEAD)"
  (cd "$TR" && $GIT tag -f t1 "$V2" >/dev/null)
  # Offline: the recorded commit, whatever the remote did since.
  # shellcheck disable=SC2086
  track v1 any --offline $LK --branch main
  # shellcheck disable=SC2086
  track v1 any --offline $LK
  # shellcheck disable=SC2086
  track v1 any --offline $LK --tag t1
  # shellcheck disable=SC2086
  track v1 any --offline $LK --rev "$V1"
  # Online: the branch and the default branch move on; a tag and --rev stay.
  # shellcheck disable=SC2086
  track v2 true $LK --branch main
  # Same commit again: unchanged (macOS may rewrite once after a bin-cache
  # miss, since the -o link and the CAS copy carry different ad-hoc signatures).
  # shellcheck disable=SC2086
  track v2 any $LK --branch main
  # shellcheck disable=SC2086
  track v2 false $LK --branch main
  # shellcheck disable=SC2086
  track v2 any $LK
  # A tag is immutable, as for git dependencies (and Go modules): once a
  # commit is cached for it, a tag moved on the remote is not followed; the
  # git cache already holds the tag, so no network query: no warning either.
  # shellcheck disable=SC2086
  track v1 any $LK --tag t1
  if grep -q "^warning: tag" "$TMP_DIR/track.err"; then
    fail "tag in the shared git cache: unexpected warning $(cat "$TMP_DIR/track.err")"
  fi
  # A fresh git cache sees the moved tag: still the recorded commit, with a warning.
  # shellcheck disable=SC2086
  (export PION_GIT_CACHE_DIR="$TMP_DIR/git_cache_fresh_$LK"; track v1 any $LK --tag t1)
  grep -q "^warning: tag \`t1\` of .* now points to ${V2%"${V2#????????????}"}, not to ${V1%"${V1#????????????}"}" "$TMP_DIR/track.err" ||
    fail "moved tag without a warning: $(cat "$TMP_DIR/track.err")"
  # shellcheck disable=SC2086
  track v1 any $LK --rev "$V1"
  # Offline after the online update: the newly recorded commit.
  # shellcheck disable=SC2086
  track v2 true --offline $LK --branch main
  export PION_GIT_CACHE_DIR="$SAVED_GIT_CACHE"
done
echo "[PASS] install re-resolution table (branch / default / tag / rev x online / offline x --locked)"
}

sec4_and_7() {
  PFX_ERR="${PFX_ERR:-$PKG_TMP_DIR/prefix_err}"
  BROKEN="$TMP_DIR/broken"
  mkdir -p "$PFX_ERR" "$BROKEN"
  printf '[package]\nname = "broken"\nversion = "0.1.0"\n' > "$BROKEN/pion.toml"
  printf 'fn main(w : World) -> Unit {\n  io_println(w, 1 + "x")\n}\n' > "$BROKEN/main.pion"
  sec4_7_batch
  [ ! -e "$PFX_ERR/bin/broken$EXE" ] || fail "failed build left an executable"
  echo "[PASS] install source classification table"
  echo "[PASS] install errors"
}

pair_a() {
  sec1_local
  sec4_and_7
  install_locks
}

pair_b() {
  sec2_git
  sec3_reg
  install_updates
}

e2e_pair pair_a pair_b
else
  PFX_ERR="$PKG_TMP_DIR/prefix_err"
  BROKEN="$TMP_DIR/broken"
  mkdir -p "$PFX_ERR" "$BROKEN"
  printf '[package]\nname = "broken"\nversion = "0.1.0"\n' > "$BROKEN/pion.toml"
  printf 'fn main(w : World) -> Unit {\n  io_println(w, 1 + "x")\n}\n' > "$BROKEN/main.pion"
  sec1_local > "$TMP_DIR/sec1.log" 2>&1 &
  _sec1_pid=$!
  _batch_rc=0
  sec4_7_batch > "$TMP_DIR/sec47.log" 2>&1 || _batch_rc=$?
  _sec1_rc=0
  wait "$_sec1_pid" || _sec1_rc=$?
  cat "$TMP_DIR/sec1.log"
  if [ "$_sec1_rc" -ne 0 ]; then
    [ "$_batch_rc" -eq 0 ] || cat "$TMP_DIR/sec47.log"
    exit "$_sec1_rc"
  fi
  echo "[SKIP] git / registry sources (file:// git URLs are exercised on POSIX hosts)"
  [ "$_batch_rc" -eq 0 ] || { cat "$TMP_DIR/sec47.log"; exit "$_batch_rc"; }
  [ ! -e "$PFX_ERR/bin/broken$EXE" ] || fail "failed build left an executable"
  echo "[PASS] install source classification table"
  echo "[PASS] install errors"
fi
echo "[SUMMARY] pkg_install: all sections PASS"
