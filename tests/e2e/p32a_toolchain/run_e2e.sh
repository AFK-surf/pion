#!/bin/sh
# P32-A end-to-end regression suite:
#   1) Relocatable zero-env install layout (<prefix>/{bin,lib,share/pion}) via PATH only
#   2) --help (exit 0), --version --json, doctor --json (ok:true)
#   3) Zero-arg default "." for check / fmt / test / run / build --release
#   4) pionc check --fix --json (auto-applies TextEdits, re-checks clean, runs clean)
#   5) pionc add + pionc remove --json (preserves comments/other sections, project stays clean)
#   6) pionc cache stats --json -> pionc clean --json -> pionc cache stats --json (0 files/bytes)
#   7) scripts/package-release.sh full archive + self-check
# Usage: sh tests/e2e/p32a_toolchain/run_e2e.sh <pionc>
set -eu

PIONC_ABS=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
OUT_DIR="$ROOT_DIR/out"

if git -C "$ROOT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  tree_state() { git -C "$ROOT_DIR" status --porcelain --untracked-files=all; }
else
  tree_state() { (cd "$ROOT_DIR" && find . -path ./out -prune -o -path ./compiler/_build -prune -o -type f -print | LC_ALL=C sort); }
fi
TREE_BEFORE=$(tree_state)

W=$(mktemp -d)
PKG_PID=""
cleanup_w() {
  if [ -n "$PKG_PID" ]; then
    kill "$PKG_PID" >/dev/null 2>&1 || true
    wait "$PKG_PID" >/dev/null 2>&1 || true
  fi
  chmod -R u+w "$W" 2>/dev/null || true
  rm -rf "$W"
}
trap cleanup_w EXIT

fail() { echo "FAIL (p32a_toolchain): $*" >&2; exit 1; }
expect() {
  printf '%s' "$1" | grep -q -- "$2" || fail "$3: expected '$2' in '$1'"
}

# --- 7) Start scripts/package-release.sh archive + self-check early -----------
# Reuse a shared archive produced by scripts/test-linux.sh when present (same
# archive + log checks below); standalone runs still execute package-release.sh.
SHARED_REL_DIR="${PION_E2E_RELEASE_DIR:-}"
SHARED_REL_ARCHIVE="${PION_E2E_RELEASE_ARCHIVE:-}"
SHARED_REL_LOG="${PION_E2E_RELEASE_LOG:-}"
SHARED_REL_READY="${PION_E2E_RELEASE_READY:-}"
USE_SHARED_REL=0
if [ -n "$SHARED_REL_LOG" ] &&
   { { [ -n "$SHARED_REL_ARCHIVE" ] && { [ -n "$SHARED_REL_READY" ] || { [ -s "$SHARED_REL_ARCHIVE" ] && [ -s "$SHARED_REL_LOG" ]; }; }; } ||
     { [ -n "$SHARED_REL_DIR" ] && { [ -n "$SHARED_REL_READY" ] || { [ -d "$SHARED_REL_DIR" ] && [ -s "$SHARED_REL_LOG" ]; }; }; }; }; then
  USE_SHARED_REL=1
else
  # Independent of sections 1-6: writes only to $W/dist and its own temp dir.
  # Reuse prebuilt out/std-c-obj when cc and as match built-with (same check as
  # prebuilt_std_c_obj); standalone runs without built-with still compile them.
  PKG_STD_C_OBJS=""
  if [ -s "$OUT_DIR/std-c-obj/built-with" ] &&
     { cc --version; as --version; } 2>/dev/null | cmp -s - "$OUT_DIR/std-c-obj/built-with"; then
    for _d in "$OUT_DIR"/std-c-obj/*/; do
      [ -d "$_d" ] && PKG_STD_C_OBJS="${_d%/}" && break
    done
  fi
  (
    export PIONC="$PIONC_ABS"
    if [ -n "$PKG_STD_C_OBJS" ]; then
      export PION_STD_C_OBJS="$PKG_STD_C_OBJS"
    fi
    sh "$ROOT_DIR/scripts/package-release.sh" "$W/dist"
  ) > "$W/pkg.log" 2>&1 &
  PKG_PID=$!
fi

# --- 1) Assemble relocatable prefix in /tmp -----------------------------------
PREFIX="$W/prefix"
mkdir -p "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/share/pion/runtime"
cp "$PIONC_ABS" "$PREFIX/bin/pionc"
cp "$OUT_DIR/qbe" "$PREFIX/bin/qbe"
chmod +x "$PREFIX/bin/pionc" "$PREFIX/bin/qbe"
cp "$OUT_DIR/libpionrt.a" "$PREFIX/lib/libpionrt.a"
cp "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$PREFIX/share/pion/pion_wasm_rt.mjs"
cp "$ROOT_DIR/runtime/pion_rt.c" "$PREFIX/share/pion/runtime/pion_rt.c"
cp "$ROOT_DIR/runtime/pion_math.c" "$PREFIX/share/pion/runtime/pion_math.c"
cp "$ROOT_DIR/runtime/pion_budget_stub.c" "$PREFIX/share/pion/runtime/pion_budget_stub.c"
cp "$ROOT_DIR/runtime/pion_rt.h" "$PREFIX/share/pion/runtime/pion_rt.h"
sh "$ROOT_DIR/scripts/stage-std.sh" "$ROOT_DIR/std" "$PREFIX/share/pion/std"

WORK="$W/work"
mkdir -p "$WORK"

(
  # Clear every PION_* variable to prove zero-env self-location via PATH alone.
  unset PION_QBE PION_RT_LIB PION_WASM_RT PION_SRC PION_TARGET PION_REGISTRY PION_CACHE_MAX_KB PION_CACHE_MAX_MB || true
  export PION_CACHE_DIR="$W/cas"
  export PATH="$PREFIX/bin:$PATH"
  cd "$WORK"

  # --- 2) --help, --version --json, doctor --json -----------------------------
  HELP_OUT=$(pionc --help)
  expect "$HELP_OUT" "pionc doctor" "--help mentions doctor"
  expect "$HELP_OUT" "pionc check \[--fix\]" "--help mentions check --fix"

  # Exercise the installed driver with isolated caches. Ask for every public
  # command in the banner, including every usage line of multi-form commands.
  python3 -S - <<'PY'
from concurrent.futures import ThreadPoolExecutor
import json, os, pathlib, re, subprocess

root = pathlib.Path("help").resolve()
root.mkdir()
env = dict(os.environ, PION_CACHE_DIR=str(root / "cas"), PION_DEP_CACHE_DIR=str(root / "deps"),
           PION_INSTALL_ROOT=str(root / "install"), PION_REGISTRY="off")

def run(*args, ok=True):
    p = subprocess.run(["pionc", *args], cwd=root, env=env, capture_output=True, text=True)
    if ok:
        assert p.returncode == 0 and not p.stderr, (args, p)
    else:
        assert p.returncode == 1 and not p.stdout.startswith("usage:"), (args, p)
    return p.stdout

def check_cmd(item):
    cmd, lines = item
    usage = run(cmd, "--help").rstrip("\n")
    if cmd in ("profile", "bench"):
        assert "examples:" in usage and "pionc " + cmd + " " in usage, usage
    else:
        assert usage == ("usage: " + lines[0] if len(lines) == 1 else "usage:\n  " + "\n  ".join(lines)), usage
    assert json.loads(run(cmd, "--json", "-h")) == {"ok": True, "usage": usage}, cmd

def check_spec(spec):
    args = spec.split()
    usage = run(*args, "-h").rstrip("\n")
    assert "pionc " + args[0] + " " in usage, usage
    assert json.loads(run(*args, "--help", "--json")) == {"ok": True, "usage": usage}, spec

def check_bad(spec):
    run(*spec.split(), "--help", ok=False)

def check_diag_flags(flags):
    run("diag", "native-size", *flags, ok=False)

def check_extra(kind):
    if kind == "test":
        test_usage = run("test", "--filter", "--json", "-h")
        for opt in ("--write-reach", "--affected-from", "--explain", "--allow-unverified-baseline"):
            assert opt in re.split(r"[\s\[\]|]+", test_usage), opt
        assert test_usage.startswith("usage:")
    elif kind == "query":
        assert "query types " in run("query", "types", "-h")
    elif kind == "cache":
        assert "cache key " in run("cache", "key", "-h")
    elif kind == "deps":
        assert run("diag", "deps", "--allow", "--json", "-h").startswith("usage:")
    elif kind == "install":
        assert run("install", "--root", "--json", "-h").startswith("usage: pionc install ")
    elif kind == "search":
        assert run("search", "--offline", "--", "--help", "--json", ok=False) == ""

workers = min(os.cpu_count() or 1, 3)
banner = run("--help")
assert banner == run("help") == run("-h")
commands = {}
for line in banner.splitlines():
    if line.startswith("  pionc ") and not line.startswith("  pionc -"):
        commands.setdefault(line.split()[1], []).append(line.strip())
assert {"test", "fmt", "build", "query", "init", "cache", "run"} <= commands.keys()
with ThreadPoolExecutor(max_workers=workers) as pool:
    list(pool.map(check_cmd, commands.items()))
assert not list(root.iterdir()), list(root.iterdir())

# A broken manifest must not be consulted, fixed, or replaced. Cache cleanup
# and compilation must not touch existing data either.
(root / "pion.toml").write_text("[broken")
(root / "app.pion").write_text("fn foo()->Int{1}")
(root / "cas" / "obj").mkdir(parents=True)
(root / "cas" / "obj" / "keep.o").write_bytes(b"keep")
def snapshot():
    return {p: (p.read_bytes(), p.stat().st_mtime_ns) if p.is_file() else None for p in root.rglob("*")}

before = snapshot()
specs = ("test --release", "init --template cli", "fetch --offline", "check --fix", "fmt app.pion",
         "build -o out", "cache clear", "cache key", "cache pack-ci", "clean --all", "query types",
         "query analyze", "query defs", "diag wasm-size", "diag deps", "diag native-size",
         "profile summary", "profile diff", "bench --release", "run --release", "search --offline")
bad_specs = ("bogus", "query bogus", "cache bogus", "diag bogus", "profile bogus",
             "query defs --include-tests", "query analyze --package x", "test --unknown")
diag_flags = (("-h", "--unknown"), ("--unknown", "-h"), ("--diff", "--help"), ("--diff", "-h"))
extras = ("test", "query", "cache", "deps", "install", "search")
with ThreadPoolExecutor(max_workers=workers) as pool:
    futs = [pool.submit(check_spec, s) for s in specs]
    futs += [pool.submit(check_bad, s) for s in bad_specs]
    futs += [pool.submit(check_diag_flags, fl) for fl in diag_flags]
    futs += [pool.submit(check_extra, k) for k in extras]
    for fut in futs:
        fut.result()
assert snapshot() == before
PY

  # The driver's options end at a run target, an evaluation or the separator.
  (
    mkdir "$WORK/args"
    cd "$WORK/args"
    BODY='let a = world_args(world); io_println(world, a[1] + ":" + a[2])'
    printf 'fn main(world : World) -> Unit { %s }\n' "$BODY" > args.pion
    [ "$(pionc run args.pion -h --json)" = "-h:--json" ] || fail "run target arguments"
    [ "$(pionc run -e "$BODY" --help --json)" = "--help:--json" ] || fail "run -e arguments"
    [ "$(pionc run --eval "$BODY" -- --json -h)" = "--json:-h" ] || fail "run --eval arguments"
    printf 'test "--help" { debug_assert(true, "ok") }\ntest "other" { debug_assert(false, "filtered") }\n' > args_test.pion
    expect "$(pionc test --filter --help --json args_test.pion)" '"failed":0' "literal help filter"
    pionc build -o --help args.pion
    [ -x ./--help ] && [ "$(./--help one two)" = "one:two" ] || fail "literal -o output"
    for spec in 'build -D' 'build -l' 'test --link' 'run -e' 'init --template'; do
      if pionc $spec --help > "$W/value.out" 2>&1; then fail "$spec consumed help as a flag"; fi
    done
  )
  echo "p32a command help, JSON, option values and run arguments: OK"

  VER_JSON=$(pionc --version --json)
  echo "p32a --version --json -> $VER_JSON"
  expect "$VER_JSON" '"version":"0.4.12"' "version json"
  expect "$VER_JSON" '"target":' "version target"

  DOC_JSON=$(pionc doctor --json)
  echo "p32a doctor --json -> $DOC_JSON"
  expect "$DOC_JSON" '"ok":true' "doctor ok"
  expect "$DOC_JSON" "$PREFIX/bin/qbe" "doctor resolves relocatable qbe"
  expect "$DOC_JSON" "$PREFIX/lib/libpionrt.a" "doctor resolves relocatable rt_lib"
  expect "$DOC_JSON" "$PREFIX/share/pion/pion_wasm_rt.mjs" "doctor resolves relocatable wasm_rt"

  # No pion.toml in empty dir -> clear error and exit 1
  mkdir -p "$WORK/empty"
  if (cd "$WORK/empty" && pionc check >/dev/null 2>&1); then
    fail "pionc check in empty dir should exit non-zero"
  fi

  # --- 3) init + zero-arg check / fmt / test / run / build --release ----------
  pionc init demo >/dev/null
  cd "$WORK/demo"
  CHK0=$(pionc check)
  expect "$CHK0" '"ok":true' "zero-arg pionc check"
  FMT0=$(pionc fmt --check --json)
  expect "$FMT0" '"ok":true' "zero-arg pionc fmt --check --json"
  TST0=$(pionc test --json)
  expect "$TST0" '"ok":true' "zero-arg pionc test --json"
  expect "$TST0" '"failed":0' "zero-arg pionc test failed=0"
  pionc run >/dev/null
  pionc build --release -o "$W/demo_rel"
  "$W/demo_rel" >/dev/null
  echo "p32a zero-arg init/check/fmt/test/run/build --release: OK"

  # --- 4) pionc check --fix --json --------------------------------------------
  mkdir -p "$WORK/fixme"
  cat > "$WORK/fixme/app.pion" <<'EOF'
fn compute(x : Int) {
  x * 2 + 1
}

pub fn main(world : World) -> Int {
  let x = 10
  x = 20
  io_println(world, "fixed=" + compute(x).to_string())
  0
}
EOF
  if pionc check --json "$WORK/fixme/app.pion" >/dev/null 2>&1; then
    fail "fixme/app.pion should fail before --fix"
  fi
  FIX_JSON=$(pionc check --fix --json "$WORK/fixme/app.pion")
  echo "p32a check --fix --json -> $FIX_JSON"
  expect "$FIX_JSON" '"ok":true' "check --fix ok"
  expect "$FIX_JSON" '"fixed":2' "check --fix applied 2 edits"
  CHK_AFTER=$(pionc check --json "$WORK/fixme/app.pion")
  expect "$CHK_AFTER" '"ok":true' "re-check after --fix ok"
  FIX_RUN=$(pionc run "$WORK/fixme/app.pion")
  [ "$FIX_RUN" = "fixed=41" ] || fail "run after --fix expected 'fixed=41', got '$FIX_RUN'"
  echo "p32a check --fix --json + run: OK ($FIX_RUN)"

  # --- 5) pionc add + pionc remove --json -------------------------------------
  cd "$WORK"
  pionc init helper >/dev/null
  cd "$WORK/demo"
  printf '\n# keep this comment\n' >> "$WORK/demo/pion.toml"
  ADD_JSON=$(pionc add --json helper --path ../helper)
  expect "$ADD_JSON" '"ok":true' "add helper"
  grep -q 'helper = { path = "../helper" }' "$WORK/demo/pion.toml" || fail "helper not in pion.toml"

  REM_JSON=$(pionc remove --json helper)
  echo "p32a remove --json -> $REM_JSON"
  expect "$REM_JSON" '"ok":true' "remove helper ok"
  expect "$REM_JSON" '"removed":"helper"' "remove helper name"
  if grep -q 'helper =' "$WORK/demo/pion.toml"; then
    fail "helper still in pion.toml after remove"
  fi
  grep -q '# keep this comment' "$WORK/demo/pion.toml" || fail "remove dropped comment"
  CHK_REM=$(pionc check)
  expect "$CHK_REM" '"ok":true' "check after remove ok"

  # Removing missing dep must fail
  if pionc remove --json nosuch >/dev/null 2>&1; then
    fail "remove of missing dep should exit non-zero"
  fi
  echo "p32a add + remove --json: OK"

  # --- 6) pionc cache stats --json -> clean --json -> cache stats --json ------
  STATS1=$(pionc cache stats --json)
  echo "p32a cache stats (before clean) -> $STATS1"
  expect "$STATS1" '"ok":true' "cache stats ok"
  FILES_BEFORE=$(printf '%s' "$STATS1" | python3 -S -c 'import json,sys; print(json.load(sys.stdin)["total_files"])')
  [ "$FILES_BEFORE" -gt 0 ] || fail "expected non-empty cache before clean, got $FILES_BEFORE"

  CLEAN_JSON=$(pionc clean --json)
  echo "p32a clean --json -> $CLEAN_JSON"
  expect "$CLEAN_JSON" '"ok":true' "clean ok"

  STATS2=$(pionc cache stats --json)
  echo "p32a cache stats (after clean) -> $STATS2"
  expect "$STATS2" '"total_files":0' "cache files zero after clean"
  expect "$STATS2" '"total_bytes":0' "cache bytes zero after clean"
)

# --- 7) Join scripts/package-release.sh archive + self-check ----------------
_pkg_rc=0
if [ "$USE_SHARED_REL" -eq 1 ]; then
  if [ -n "$SHARED_REL_READY" ]; then
    _deadline=$(( $(date +%s) + 180 ))
    while [ ! -s "$SHARED_REL_READY" ]; do
      if [ "$(date +%s)" -ge "$_deadline" ]; then
        [ -s "$SHARED_REL_LOG" ] && cat "$SHARED_REL_LOG" >&2 || true
        fail "timed out waiting for shared release sentinel $SHARED_REL_READY"
      fi
      sleep 0.05 2>/dev/null || sleep 1
    done
    _pkg_rc="$(tr -d '[:space:]' < "$SHARED_REL_READY")"
  fi
  [ -s "$SHARED_REL_LOG" ] && cat "$SHARED_REL_LOG"
  case "$_pkg_rc" in 0) ;; *) fail "shared package-release.sh failed (exit $_pkg_rc)" ;; esac
  ARCHIVE_LIST=""
  _reused_arch=""
  if [ -n "$SHARED_REL_ARCHIVE" ]; then
    [ -s "$SHARED_REL_ARCHIVE" ] || fail "missing shared release archive $SHARED_REL_ARCHIVE"
    _reused_arch="$SHARED_REL_ARCHIVE"
    case "$SHARED_REL_ARCHIVE" in
      *.zip) ARCHIVE_LIST="$(python3 -S -c 'import sys, zipfile; print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "$SHARED_REL_ARCHIVE")" ;;
      *) ARCHIVE_LIST="$(tar -tzf "$SHARED_REL_ARCHIVE")" ;;
    esac
  else
    for A in "$SHARED_REL_DIR"/pion-*.tar.gz; do
      [ -s "$A" ] || continue
      _reused_arch="$A"
      ARCHIVE_LIST="$ARCHIVE_LIST$(tar -tzf "$A")"
    done
    for A in "$SHARED_REL_DIR"/pion-*.zip; do
      [ -s "$A" ] || continue
      _reused_arch="$A"
      ARCHIVE_LIST="$ARCHIVE_LIST$(python3 -S -c 'import sys, zipfile; print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "$A")"
    done
    [ -n "$_reused_arch" ] || fail "missing shared release archive in $SHARED_REL_DIR"
  fi
  echo "p32a_toolchain: reused shared release archive $_reused_arch"
else
  wait "$PKG_PID" || _pkg_rc=$?
  PKG_PID=""
  cat "$W/pkg.log"
  [ "$_pkg_rc" -eq 0 ] || fail "package-release.sh failed (exit $_pkg_rc)"
  # The archive ships the standard library (`{ std = true }`, resolved from
  # share/pion/std by the self-check's `pionc init` + `run`) with each package's
  # pion.toml and csrc/, and without e2e/ or *_test.pion.
  ARCHIVE_LIST=""
  for A in "$W"/dist/pion-*.tar.gz; do
    [ -f "$A" ] && ARCHIVE_LIST="$ARCHIVE_LIST$(tar -tzf "$A")"
  done
  for A in "$W"/dist/pion-*.zip; do
    [ -f "$A" ] && ARCHIVE_LIST="$ARCHIVE_LIST$(python3 -S -c 'import sys, zipfile; print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "$A")"
  done
fi
for F in share/pion/std/os/pion.toml share/pion/std/os/target_native.pion share/pion/std/os/target_wasm.pion share/pion/std/os/csrc/os_posix.c share/pion/std/tls/csrc/tls_openssl.c share/pion/std/http/http.pion; do
  printf '%s\n' "$ARCHIVE_LIST" | grep -q "/$F\$" || fail "release archive misses $F"
done
if printf '%s\n' "$ARCHIVE_LIST" | grep -q '_test\.pion$\|_test_[^/]*$\|/std/[^/]*/e2e/'; then
  fail "release archive ships std tests or e2e"
fi

TREE_AFTER=$(tree_state)
[ "$TREE_BEFORE" = "$TREE_AFTER" ] || fail "source tree changed: $TREE_AFTER"
echo "p32a_toolchain e2e: ALL CHECKS PASSED (zero-env relocatable, --fix, doctor, cache/clean, remove, package-release)"
