#!/bin/sh
# Compile-time builtins (SPEC §3.3): `include_str`, `include_bytes`,
# `pkg_version()` and `build_define` + `-D KEY=VALUE`, each only as the whole
# initializer of a top-level `let`.
#   1. accepted: one table row per pipeline (workspace DAG, single package,
#      multi-file units, manifest-less, run, test, bench, `--emit-*`, check,
#      lint, check --server; Native and Wasm32): the build, run, test and
#      bench rows check the values of all four builtins (program output or
#      checks in the test / bench blocks), the check, lint and server
#      rows zero diagnostics; used from generic code, default arguments,
#      closures and a dependent package (which reads the owner's symbol: one
#      copy in the program);
#   2. refused: every other position x the four builtins (`E_EMBED_CONTEXT`
#      where written, with a fix-it; a dependent build fails the same way),
#      and every declared type but the builtin's (`E_TYPE_MISMATCH`);
#   2b. refused before they could run: a trait method parameter default
#      (`E_TRAIT_METHOD_SIGNATURE` at the trait) and a closure parameter
#      default (`E_PARSE`) holding a builtin call;
#   3. consumers x bad inputs: every command reports the same code at the same
#      place for a missing file, an escape, invalid UTF-8, a bad position and
#      an embed error next to a type error (both, in order); 3a. a program
#      without builtins reports its type errors as before; 3b. warm and
#      parallel: the same diagnostics cold and warm, with one job or two;
#   4. path errors, device names, letter case, CRLF, FIFO, `-D` errors;
#   5. CAS keys; 6. script mode; 7. check --server across requests;
#   8. builtin names (shadowing); 9. review probes of #584; 10. the request
#   record, determinism, deletion; 11. pipeline seams (cache order, two
#   processes, same content in two packages, the opened-object checks,
#   whose version an executable and its library read).
# Native Windows (and PION_E2E_EMBED_SAMPLE=1) runs a sample; macOS and
# Linux run everything. Sampled: 1. (the rows listed at ACCEPT below), 3. and
# 11. a) (a subset of rows each). Not run on Windows: 2., 2b., the refused
# types and 3a. (front-end diagnostics, the same on every target: macOS and
# Linux). Run in full on Windows: 3b., 4.-10., 11. b)-e). `SAMPLE:` lines say
# how many rows ran.
# Process creation is what costs on Windows (MSYS2): sections 4.-11. keep their
# generated files, JSON checks and request-record damage in checks.py (three
# Python processes in all, beside the tables), read program output with shell
# builtins instead of `$(... | tr | head)` pipelines, and print their `ok`
# lines once checks.py has run the checks before them.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$PWD/$PIONC" ;;
esac
case "$0" in */*) HERE=${0%/*} ;; *) HERE=. ;; esac
ROOT_DIR="$(CDPATH= cd -- "$HERE/../../.." && pwd)"
CHECKS_PY="$ROOT_DIR/tests/e2e/embed_build_info/checks.py"
TMP_DIR="$(mktemp -d)"
PY_PID=""
# Every exit (fail, set -e, the end) first lets the background tables finish:
# .stop makes them start nothing new, and no signal goes to a PID that may be
# gone. Only then is TMP_DIR removed; the exit status is kept.
cleanup() {
  rc=$?
  if [ -n "$PY_PID" ]; then
    : > "$TMP_DIR/.stop" 2>/dev/null || :
    wait "$PY_PID" 2>/dev/null || :
  fi
  rm -rf "$TMP_DIR"
  exit "$rc"
}
trap cleanup EXIT
ORIG_PION_CACHE_DIR="${PION_CACHE_DIR:-}"
export PION_CACHE_DIR="$TMP_DIR/cas"
cd "$TMP_DIR"

fail() {
  echo "FAIL: embed_build_info: $*" >&2
  exit 1
}

# Native Windows Python needs Windows paths.
PY_PIONC="$PIONC"
PY_TMP="$TMP_DIR"
PY_WASM_RT="$ROOT_DIR/runtime/pion_wasm_rt.mjs"
NL='
'
if command -v cygpath >/dev/null 2>&1; then
  _w="$(cygpath -w "$PIONC" "$TMP_DIR" "$PY_WASM_RT")"
  PY_PIONC=${_w%%"$NL"*}
  _w=${_w#*"$NL"}
  PY_TMP=${_w%%"$NL"*}
  PY_WASM_RT=${_w#*"$NL"}
fi
# The directories and generated files of 4.-11. (and the cache directory).
python3 -SE "$CHECKS_PY" fixtures "$PY_TMP"

# Reuse an existing warm ccver/ directory at zero cost; otherwise warm immutable
# compiler/linker probes once so isolated per-row CAS dirs skip redundant probes.
_ccver_nonempty() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 1
  for _cf in "$1"/*; do
    [ -f "$_cf" ] && return 0
  done
  return 1
}
_ccver_src=""
if _ccver_nonempty "${PION_E2E_CCVER_SEED:-}"; then
  _ccver_src="$PION_E2E_CCVER_SEED"
elif [ -n "$ORIG_PION_CACHE_DIR" ] && _ccver_nonempty "$ORIG_PION_CACHE_DIR/ccver"; then
  _ccver_src="$ORIG_PION_CACHE_DIR/ccver"
else
  CCVER_SEED_CAS="$TMP_DIR/ccver_seed"
  mkdir -p "$TMP_DIR/ccver_pkg/src" "$CCVER_SEED_CAS"
  printf '[package]\nname = "ccseed"\nversion = "0.1.0"\n' > "$TMP_DIR/ccver_pkg/pion.toml"
  printf 'pub fn main(w : World) -> Int { io_println(w, "ok"); 0 }\n' > "$TMP_DIR/ccver_pkg/src/main.pion"
  if PION_CACHE_DIR="$CCVER_SEED_CAS" "$PIONC" build -o "$TMP_DIR/ccseed_bin" "$TMP_DIR/ccver_pkg" >/dev/null 2>&1 && _ccver_nonempty "$CCVER_SEED_CAS/ccver"; then
    _ccver_src="$CCVER_SEED_CAS/ccver"
  fi
fi
if [ -n "$_ccver_src" ]; then
  if command -v cygpath >/dev/null 2>&1; then
    PION_E2E_CCVER_SEED="$(cygpath -w "$_ccver_src")"
  else
    PION_E2E_CCVER_SEED="$_ccver_src"
  fi
  export PION_E2E_CCVER_SEED
fi

# Host abilities (each detected on its own).
SYMLINKS=1
printf 'x' > "$TMP_DIR/probe/t"
ln -s t "$TMP_DIR/probe/l" 2>/dev/null || SYMLINKS=0
# MSYS `ln -s` may silently copy instead: only a real link counts.
if [ "$SYMLINKS" = "1" ] && [ ! -L "$TMP_DIR/probe/l" ]; then
  SYMLINKS=0
fi
FIFO_OK=1
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) FIFO_OK=0 ;; esac
if [ "$FIFO_OK" = "1" ] && ! mkfifo "$TMP_DIR/probe/f" 2>/dev/null; then
  FIFO_OK=0
fi
HAVE_NODE=0
command -v node >/dev/null 2>&1 && HAVE_NODE=1

# --- 1.-3. and 11. a)-d): the tables (Python, in the background, beside 4.-10.) ---
python3 -S - "$PY_PIONC" "$PY_TMP" "$HAVE_NODE" "$PY_WASM_RT" "$SYMLINKS" > "$TMP_DIR/tables.log" 2>&1 <<'PY' &
import concurrent.futures as cf, hashlib, json, os, random, re, shutil, subprocess, sys, threading
pionc, tmp, have_node, wasm_rt = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4]
root = os.path.join(tmp, "tables")
EXE = ".exe" if os.name == "nt" else ""
JOBS = min(os.cpu_count() or 1, 8)
# Windows (slow process creation, the tightest CI job): every pipeline,
# consumer and builtin at least once.
SAMPLE = os.name == "nt" or os.environ.get("PION_E2E_EMBED_SAMPLE") == "1"
errors = []
rows = {}

def count(table, ran, total):
    rows[table] = (ran, total)

# run_e2e.sh is exiting (it waits for this process): start nothing new.
STOP = os.path.join(tmp, ".stop")
def stopped():
    return os.path.exists(STOP)

def _link_or_copy(src, dst):
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)

CCVER_SEED = os.environ.get("PION_E2E_CCVER_SEED", "")
if not (CCVER_SEED and os.path.isdir(CCVER_SEED)):
    CCVER_SEED = ""

_CCVER_LOCK = threading.Lock()
_CCVER_DONE = set()

def seed_ccver(cas):
    if not CCVER_SEED or not cas:
        return
    with _CCVER_LOCK:
        if cas in _CCVER_DONE:
            return
        dst = os.path.join(cas, "ccver")
        if os.path.isdir(dst):
            _CCVER_DONE.add(cas)
            return
        tmp_dst = dst + ".tmp.%d.%d" % (os.getpid(), threading.get_ident())
        os.makedirs(tmp_dst, exist_ok=True)
        for fn in os.listdir(CCVER_SEED):
            sp = os.path.join(CCVER_SEED, fn)
            dp = os.path.join(tmp_dst, fn)
            if os.path.isfile(sp):
                _link_or_copy(sp, dp)
        try:
            os.rename(tmp_dst, dst)
        except OSError:
            shutil.rmtree(tmp_dst, ignore_errors=True)
        _CCVER_DONE.add(cas)

def run(args, cas, stdin=None, cwd=None, env_extra=None):
    if stopped():
        return 1, "stopped: run_e2e.sh is exiting"
    seed_ccver(cas)
    env = dict(os.environ, PION_CACHE_DIR=cas)
    if env_extra:
        env.update(env_extra)
    p = subprocess.run([pionc] + args, input=stdin, capture_output=True, encoding="utf-8", errors="replace", env=env, cwd=cwd, timeout=300)
    return p.returncode, p.stdout + p.stderr

def exe_out(path):
    if stopped():
        return 1, "stopped: run_e2e.sh is exiting"
    if path.endswith(".wasm"):
        r = subprocess.run(["node", wasm_rt, path], capture_output=True, encoding="utf-8", errors="replace", timeout=120)
    else:
        r = subprocess.run([path], capture_output=True, encoding="utf-8", errors="replace", timeout=120)
    return r.returncode, r.stdout.replace("\r", "")

def rmtree(path):
    # (Windows: a read-only file is cleared before it is removed.)
    def onerror(fn, p, _exc):
        os.chmod(p, 0o700)
        fn(p)
    shutil.rmtree(path, onerror=onerror)

def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="\n") as f:
        f.write(text)

def writeb(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)

DIAG = re.compile(r'"line":(\d+),"col":(\d+),"code":"(E_[A-Z0-9_]+)"')
def diags(out):
    return sorted(set((c, int(l), int(col)) for l, col, c in DIAG.findall(out.replace('\\"', '"'))))

def toml(name, version="1.0.0", deps=""):
    return '[package]\nname = "%s"\nversion = "%s"\n%s' % (name, version, ("\n[dependencies]\n" + deps) if deps else "")

# ---- 1. accepted: one row per pipeline ----------------------------------------------
small = bytes(range(256))
_rng7 = random.Random(7)
large = (_rng7.randbytes(300000) if hasattr(_rng7, "randbytes") else bytes(_rng7.getrandbits(8) for _ in range(300000))) + bytes(range(256))
text = b"h\xc3\xa9llo \"embed\"\n\\n\t\xe2\x9c\x93"
def fnv(b):
    h = 1469598103934665603
    for x in b:
        h = ((h ^ x) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return h - (1 << 64) if h >= 1 << 63 else h
DIGEST_FN = ('fn digest(b : ImmBytes) -> String {\n  let mut h = 1469598103934665603L\n  let mut i = 0\n'
             '  while i < b.length() {\n    h = (h ^ b[i].to_int().to_int64()) * 1099511628211L\n    i = i + 1\n  }\n'
             '  b.length().to_string() + ":" + h.to_string()\n}\n')
LETS = ('let TEXT : String = include_str("data/text.txt")\n'
        'let SMALL : ImmBytes = include_bytes("data/small.bin")\n'
        'let SMALL_AGAIN : ImmBytes = include_bytes("data/small.bin")\n'
        'let LARGE : ImmBytes = include_bytes("data/large.bin")\n'
        'let VERSION : String = pkg_version()\n'
        'let SHA : Option[String] = build_define("GIT_SHA")\n')
SHOW = ('fn show(world : World) -> Unit {\n'
        '  io_println(world, digest(SMALL) + " " + digest(LARGE))\n'
        '  io_println(world, if physical_equal(SMALL, SMALL_AGAIN) { "shared" } else { "copied" })\n'
        '  io_println(world, TEXT)\n'
        '  io_println(world, "v=" + VERSION + " sha=" + SHA.unwrap_or("none"))\n'
        '}\n')
# The four values as a `test` / `bench` block checks them (`test` runs with
# `-D GIT_SHA=abc123`; `bench` takes no `-D`).
def all_four(version, sha="abc123"):
    # (`if` + `panic`, not `debug_assert`: `bench` strips `debug_assert`.)
    return ('if !(TEXT.length() == %d && SMALL.length() == 256 && LARGE.length() == %d && LARGE[300255] == 255.to_byte()) {\n    panic("files")\n  }\n'
            '  if !(VERSION == "%s" && SHA.unwrap_or("none") == "%s") {\n    panic("version, define")\n  }\n' % (len(text), len(large), version, sha))
def expect_show(version, sha):
    return "%d:%d %d:%d\nshared\n%s\nv=%s sha=%s\n" % (len(small), fnv(small), len(large), fnv(large), text.decode("utf-8"), version, sha)
def data_files(src_dir):
    writeb(os.path.join(src_dir, "data", "small.bin"), small)
    writeb(os.path.join(src_dir, "data", "large.bin"), large)
    writeb(os.path.join(src_dir, "data", "text.txt"), text)

# Workspace: `ws/app` (two files) depends on `ws/lib`, whose top-level lets are
# read by its generic fn, a default argument and a closure, from `app`.
WS = os.path.join(root, "ws")
data_files(os.path.join(WS, "app", "src"))
write(os.path.join(WS, "app", "pion.toml"), toml("app", "1.4.2", 'lib = { path = "../lib" }\n'))
write(os.path.join(WS, "app", "src", "main.pion"),
      'import "lib"\n\n' + LETS + "\n" + DIGEST_FN + "\n" + SHOW + "\n"
      'pub fn main(world : World) -> Int {\n  show(world)\n'
      '  io_println(world, lib::gen(1) + " " + lib::dflt() + " " + lib::tiny_info() + " " + again())\n  0\n}\n\n'
      'bench "b" {\n  ' + all_four("1.4.2", "none") + '}\n')
write(os.path.join(WS, "app", "src", "again.pion"),
      'let LARGE_AGAIN : ImmBytes = include_bytes("data/large.bin")\n\nfn again() -> String {\n  (LARGE_AGAIN.length() + SMALL.length()).to_string()\n}\n')
write(os.path.join(WS, "app", "src", "app_test.pion"),
      'let LAST : ImmBytes = include_bytes("data/large.bin")\n\n'
      'test "embedded values in a test binary" {\n  debug_assert(LAST[300255] == 255.to_byte(), "last byte")\n'
      '  ' + all_four("1.4.2") + '}\n')
writeb(os.path.join(WS, "lib", "src", "banner.txt"), b"lib-banner-marker")
writeb(os.path.join(WS, "lib", "src", "tiny.bin"), bytes([0, 200, 255, 7]))
write(os.path.join(WS, "lib", "pion.toml"), toml("lib", "0.3.0"))
write(os.path.join(WS, "lib", "src", "lib.pion"),
      'let BANNER : String = include_str("banner.txt")\nlet LVER : String = pkg_version()\n'
      'let TINY : ImmBytes = include_bytes("tiny.bin")\nlet LSHA : Option[String] = build_define("GIT_SHA")\n\n'
      'pub fn gen[T](x : T) -> String {\n  let f = fn() -> String { BANNER + "@" + LVER }\n  f()\n}\n\n'
      'pub fn dflt(s : String = BANNER) -> String {\n  s + "/" + LSHA.unwrap_or("none")\n}\n\n'
      'pub fn tiny_info() -> String {\n  TINY.length().to_string() + "," + TINY[1].to_int().to_string()\n}\n\n'
      'pub fn one() -> Int {\n  1\n}\n\npub fn two() -> Int {\n  2\n}\n')
def ws_expect(sha):
    return expect_show("1.4.2", sha) + "lib-banner-marker@0.3.0 lib-banner-marker/%s 4,200 %d\n" % (sha, len(large) + len(small))

# Single package (one file) and multi-file units (two files, no dependency).
SP = os.path.join(root, "sp")
data_files(os.path.join(SP, "src"))
write(os.path.join(SP, "pion.toml"), toml("sp", "2.0.0"))
write(os.path.join(SP, "src", "main.pion"), LETS + "\n" + DIGEST_FN + "\n" + SHOW + "\npub fn main(world : World) -> Int {\n  show(world)\n  0\n}\n")
# (Multi-file units: a manifest-less directory, so `pkg_version()` is the
# `ml pkg_version` row.)
MU = os.path.join(root, "mu")
data_files(MU)
NOVER = LETS.replace('let VERSION : String = pkg_version()\n', 'let VERSION : String = "none"\n')
write(os.path.join(MU, "main.pion"), NOVER + "\n" + SHOW + "\npub fn main(world : World) -> Int {\n  show(world)\n  io_println(world, other())\n  0\n}\n")
write(os.path.join(MU, "other.pion"), DIGEST_FN + '\nlet OTHER : String = include_str("data/text.txt")\n\nfn other() -> String {\n  OTHER.length().to_string()\n}\n')
write(os.path.join(MU, "mu_test.pion"), 'test "units" {\n  debug_assert(OTHER == TEXT, "same text")\n  ' + all_four("none") + '}\n')
# Manifest-less: no pion.toml, so `pkg_version()` is `E_EMBED_NO_VERSION`.
ML = os.path.join(root, "ml")
data_files(ML)
write(os.path.join(ML, "main.pion"), LETS.replace('let VERSION : String = pkg_version()\n', 'let VERSION : String = "none"\n') + "\n" + DIGEST_FN + "\n" + SHOW +
      "\npub fn main(world : World) -> Int {\n  show(world)\n  0\n}\n\nbench \"b\" {\n  " + all_four("none", "none") + "}\n")
write(os.path.join(ML, "main_test.pion"), 'test "ml" {\n  ' + all_four("none") + '}\n')
MLV = os.path.join(root, "mlv")
write(os.path.join(MLV, "main.pion"), 'let V : String = pkg_version()\n\npub fn main(world : World) -> Int {\n  io_println(world, V)\n  0\n}\n')

def unit_diag(path):
    d = json.load(open(path))
    return d.get("cas", {})

def accept_row(name):
    d = os.path.join(root, "acc", name)
    os.makedirs(d, exist_ok=True)
    # Reuse a per-fixture CAS across rows that do not assert cold/warm hit counts
    # (mu native keeps a private CAS because it checks cold miss + warm 0-miss rebuild).
    if name.startswith("ws") or name in ("check", "lint", "check --server"):
        cas = os.path.join(root, "acc", "_cas_ws")
    elif name.startswith("ml"):
        cas = os.path.join(root, "acc", "_cas_ml")
    elif name.startswith("sp"):
        cas = os.path.join(root, "acc", "_cas_sp")
    else:
        cas = os.path.join(d, "cas")
    os.makedirs(cas, exist_ok=True)
    defs = ["-D", "GIT_SHA=abc123"]
    def build_run(target, extra, pkg, want):
        out = os.path.join(d, "bin" + (".wasm" if target else EXE))
        rc, o = run(["build"] + extra + (["--target", "wasm32"] if target else []) + defs + ["-o", out, pkg], cas)
        if rc != 0:
            return "build: " + o[:600]
        rc, got = exe_out(out)
        if got != want:
            return "output %r, want %r" % (got, want)
        return ""
    if name == "ws native dev":
        return build_run(False, [], os.path.join(WS, "app"), ws_expect("abc123"))
    if name == "ws native release":
        return build_run(False, ["--release"], os.path.join(WS, "app"), ws_expect("abc123"))
    if name == "ws wasm32 dev":
        return build_run(True, [], os.path.join(WS, "app"), ws_expect("abc123"))
    if name == "ws wasm32 release":
        return build_run(True, ["--release"], os.path.join(WS, "app"), ws_expect("abc123"))
    if name == "ws run":
        rc, o = run(["run"] + defs + [os.path.join(WS, "app")], cas)
        return "" if rc == 0 and o.replace("\r", "").endswith(ws_expect("abc123")) else "run: " + o[:600]
    if name in ("ws test", "ws test wasm32"):
        rc, o = run(["test"] + defs + (["--target", "wasm32"] if "wasm" in name else []) + [os.path.join(WS, "app")], cas)
        return "" if rc == 0 else "test: " + o[:600]
    if name in ("ws bench", "ws bench wasm32"):
        rc, o = run(["bench", "--iters", "1", "--samples", "1"] + (["--target", "wasm32"] if "wasm" in name else []) + [os.path.join(WS, "app")], cas)
        return "" if rc == 0 else "bench: " + o[:600]
    if name == "ws emit-ssa":
        # Self-contained (no external blob symbol), and the dependency's values
        # are its own data, read through its symbols: one copy in the program.
        ssa = os.path.join(d, "p.ssa")
        e = build_run(False, ["--emit-ssa", ssa], os.path.join(WS, "app"), ws_expect("abc123"))
        if e:
            return e
        t = open(ssa, encoding="latin-1").read()
        if re.search(r"pion_embed_[0-9a-f]{64}", t):
            return "--emit-ssa references an external blob symbol"
        if t.count("lib-banner-marker") != 1:
            return "the dependency's embedded text occurs %d times in the program" % t.count("lib-banner-marker")
        return ""
    if name in ("sp native", "sp wasm32"):
        return build_run("wasm" in name, [], SP, expect_show("2.0.0", "abc123"))
    if name in ("mu native", "mu wasm32"):
        want = expect_show("none", "abc123") + "%d\n" % len(text)
        dg = os.path.join(d, "diag.json")
        e = build_run("wasm" in name, ["--diag-compile=" + dg], MU, want)
        if e:
            return e
        if "wasm" not in name:
            c = unit_diag(dg)
            if c.get("scope") != "native_units" or c.get("hit", 0) + c.get("miss", 0) < 2:
                return "not built as units: %r" % (c,)
            e = build_run(False, ["--diag-compile=" + dg], MU, want)
            c = unit_diag(dg)
            if e or c.get("miss") != 0:
                return "unit rebuild: %s %r" % (e, c)
        return ""
    if name == "mu test":
        rc, o = run(["test"] + defs + [MU], cas)
        return "" if rc == 0 else "test: " + o[:600]
    if name in ("ml native", "ml wasm32"):
        return build_run("wasm" in name, [], os.path.join(ML, "main.pion"), expect_show("none", "abc123"))
    if name == "ml run":
        rc, o = run(["run"] + defs + [os.path.join(ML, "main.pion")], cas)
        return "" if rc == 0 and o.replace("\r", "").endswith(expect_show("none", "abc123")) else "run: " + o[:600]
    if name == "ml test":
        rc, o = run(["test"] + defs + [ML], cas)
        return "" if rc == 0 else "test: " + o[:600]
    if name == "ml bench":
        rc, o = run(["bench", "--iters", "1", "--samples", "1"] + [os.path.join(ML, "main.pion")], cas)
        return "" if rc == 0 else "bench: " + o[:600]
    if name == "ml pkg_version":
        rc, o = run(["check", "--json", os.path.join(MLV, "main.pion")], cas)
        return "" if ("E_EMBED_NO_VERSION", 1, 18) in diags(o) else "pkg_version without pion.toml: " + o[:600]
    if name == "names, not calls":
        rc, o = run(["run", os.path.join(NAMES, "main.pion")], cas)
        return "" if rc == 0 and o.replace("\r", "").strip().endswith("v1") else "names: " + o[:400]
    if name in ("check", "lint"):
        rc, o = run([name, "--json", os.path.join(WS, "app")], cas)
        return "" if rc == 0 else name + ": " + o[:600]
    if name == "check --server":
        rc, o = run(["check", "--server", os.path.join(WS, "app")], cas, stdin='{"id":1}\n{"id":2,"include_tests":true}\n')
        lines = [json.loads(l) for l in o.splitlines() if l.strip().startswith("{")]
        return "" if len(lines) == 2 and all(x.get("diagnostics") == [] for x in lines) else "server: " + o[:600]
    return "unknown row " + name

# The four names used as ordinary names (a package `let`, a closure
# parameter, a local closure called by that name, a function's default): no
# diagnostic.
NAMES = os.path.join(root, "names")
write(os.path.join(NAMES, "main.pion"), 'let pkg_version : String = "v"\n\npub fn k() -> Int {\n  let g = fn(include_str : Int) -> Int { include_str }\n  g(1)\n}\n\npub fn l() -> Int {\n  let include_str = fn(x : Int) -> Int { x }\n  include_str(1)\n}\n\npub fn f() -> Int {\n  let g = fn(include_bytes : Int, b : String) -> Int { include_bytes }\n  g(1, "x")\n}\n\nfn takes(s : String = pkg_version) -> String {\n  s\n}\n\npub fn main(world : World) -> Int {\n  io_println(world, takes() + (f() + k() + l() - 2).to_string())\n  0\n}\n')
ACCEPT = ["ws native dev", "ws native release", "ws run", "ws test", "ws bench", "ws emit-ssa",
          "sp native", "mu native", "mu test", "ml native", "ml run", "ml test", "ml bench", "ml pkg_version",
          "check", "lint", "check --server", "names, not calls"]
if have_node:
    ACCEPT += ["ws wasm32 dev", "ws wasm32 release", "ws test wasm32", "ws bench wasm32", "sp wasm32", "mu wasm32", "ml wasm32"]
ACCEPT_ALL = len(ACCEPT)
if SAMPLE:
    # Windows keeps the rows that build, link and run a PE/COFF executable
    # with the values in it: a dependency's values read through its symbols
    # (ws native dev), release section GC (ws native release), `run`, a test
    # binary (ws test), the blob symbols and one copy of the dependency's text
    # in the emitted program (ws emit-ssa), several units (mu native), no
    # manifest (ml native). Not run on Windows, covered on macOS and Linux
    # only (Windows itself is not covered for these combinations):
    #   ws bench, ml bench   the bench pipeline over the same values
    #   sp native            one package, one file (ws covers the code paths)
    #   mu test, ml test     `test` on units / without a manifest (ws test)
    #   ml run               `run` without a manifest (ws run, ml native)
    #   ml pkg_version       E_EMBED_NO_VERSION from `check`
    #   check, lint, check --server   zero diagnostics on the workspace
    #   names, not calls     the builtin names used as ordinary names
    ACCEPT = [r for r in ACCEPT if r in ("ws native dev", "ws native release", "ws run", "ws test", "ws emit-ssa", "mu native", "ml native")]
# Submit every independent table into one bounded pool to avoid per-table tail drains.
POOL = cf.ThreadPoolExecutor(JOBS)
count("accepted pipelines", len(ACCEPT), ACCEPT_ALL)

# ---- 2. refused: every other position x the four builtins ---------------------------
BUILTINS = [
    # name, call, type, a `#json(default = ...)` / larger expression of a plain type
    ("include_str", 'include_str("a.txt")', "String", 'include_str("a.txt")', "String"),
    ("include_bytes", 'include_bytes("a.txt")', "ImmBytes", 'include_bytes("a.txt").length()', "Int"),
    ("pkg_version", "pkg_version()", "String", "pkg_version()", "String"),
    ("build_define", 'build_define("K")', "Option[String]", 'build_define("K")', "Option[String]"),
]
def refused_source(call, ty, jexpr, jty):
    parts = [
        ("fn body", "pub fn p1() -> %s {\n  @\n}\n" % ty),
        ("generic body", "pub fn p2[T](x : T) -> %s {\n  @\n}\n" % ty),
        ("default argument", "pub fn p3(v : %s = @) -> %s {\n  v\n}\n" % (ty, ty)),
        ("closure", "pub fn p4() -> %s {\n  let f = fn() -> %s { @ }\n  f()\n}\n" % (ty, ty)),
        ("local let", "pub fn p5() -> %s {\n  let v : %s = @\n  v\n}\n" % (ty, ty)),
        ("#json(default = ...)", "#derive(Json)\npub struct Cj {\n  #json(default = %%J%%)\n  pub v : %s\n}\n" % jty),
        ("larger expression", "let BIG : (%s, %s) = (@, @)\n" % (ty, ty)),
        ("#thread_local let", "#thread_local\nlet TL : %s = @\n" % ty),
        ("#no_io fn", "#no_io\nfn pv(x : Int) -> Int {\n  let _ = @\n  x\n}\n"),
    ]
    src = 'import "json"\n\n'
    want = []
    for label, t in parts:
        t = t.replace("%J%", jexpr) if "#json" in label else t
        lines = t.split("\n")
        base = src.count("\n") + 1
        for li, l in enumerate(lines):
            if "@" in l:
                rl = l.replace("@", call)
                at = rl.find(call)
                while at >= 0:
                    want.append(("E_EMBED_CONTEXT", base + li, at + 1))
                    at = rl.find(call, at + 1)
            if "#json(default = " in l:
                want.append(("E_EMBED_CONTEXT", base + li, l.index("#json(default = ") + len("#json(default = ") + 1))
        src += t.replace("@", call) + "\n"
    return src, sorted(set(want))
def refused_row(bn):
    name, call, ty, jexpr, jty = [b for b in BUILTINS if b[0] == bn][0]
    d = os.path.join(root, "ref", bn)
    src, want = refused_source(call, ty, jexpr, jty)
    write(os.path.join(d, "lib", "pion.toml"), toml("rl", "1.0.0", "json = { std = true }\n"))
    write(os.path.join(d, "lib", "src", "a.txt"), "a")
    write(os.path.join(d, "lib", "src", "lib.pion"), src)
    write(os.path.join(d, "app", "pion.toml"), toml("ra", "1.0.0", 'rl = { path = "../lib" }\n'))
    write(os.path.join(d, "app", "src", "main.pion"), 'import "rl"\n\npub fn main(world : World) -> Int {\n  0\n}\n')
    cas = os.path.join(root, "ref", "cas")
    res = []
    rc, o = run(["check", "--json", os.path.join(d, "lib")], cas)
    got = diags(o)
    try:
        fix_ok = all(x["fixit"] and "top level" in x["fixit"] for x in json.loads(o)["diagnostics"])
    except Exception:
        fix_ok = False
    if got != want or not fix_ok:
        res.append("%s: check gave %r, want %r (fix-its %s)" % (bn, got, want, fix_ok))
    rc, o = run(["build", "-o", os.path.join(d, "app_bin" + EXE), os.path.join(d, "app")], cas)
    if rc == 0 or diags(o) != want:
        res.append("%s: dependent build rc %d gave %r" % (bn, rc, diags(o)))
    return res
REFUSED_NAMES = [] if SAMPLE else [b[0] for b in BUILTINS]

# ---- 2b. refused defaults: no builtin call can sit in a default that never runs -----
# A trait method parameter takes no default (`E_TRAIT_METHOD_SIGNATURE` at the
# trait declaration, whether the method is called or not) and a closure
# parameter none (`E_PARSE`, nested in another default too): a builtin call
# written there is refused with the default itself, reads no file, records
# no request and builds nothing.
def refused_default_cells(call, ty):
    return [
        ("trait default, method never called", "E_TRAIT_METHOD_SIGNATURE", "pub trait Tr {\n  fn m(self : Self, v : %s = @) -> Int\n}\n" % ty),
        ("trait default, method called", "E_TRAIT_METHOD_SIGNATURE", "pub trait Tc {\n  fn mc(self : Self, v : %s = @) -> String\n}\n\npub struct Sc {\n  n : Int\n}\n\nimpl Tc for Sc {\n  fn mc(self : Sc, v : %s) -> String {\n    \"called\"\n  }\n}\n\npub fn main(world : World) -> Int {\n  io_println(world, Sc::{ n: 1 }.mc())\n  0\n}\n" % (ty, ty)),
        ("closure in a trait default", "E_PARSE", "pub trait Tn {\n  fn mn(self : Self, v : Int = { let g = fn(x : %s = @) -> Int { 1 }; 1 }) -> Int\n}\n" % ty),
        ("closure default", "E_PARSE", "pub fn main(world : World) -> Int {\n  let g = fn(v : %s = @) -> Int { 1 }\n  io_println(world, g().to_string())\n  0\n}\n" % ty),
        ("closure in a closure default", "E_PARSE", "pub fn main(world : World) -> Int {\n  let g = fn(v : Int = { let h = fn() -> %s { @ }; 1 }) -> Int { v }\n  io_println(world, g(1).to_string())\n  0\n}\n" % ty),
    ]
def refused_default_row(bn):
    name, call, ty, jexpr, jty = [b for b in BUILTINS if b[0] == bn][0]
    res = []
    for ci, (cell, code, tmpl) in enumerate(refused_default_cells(call, ty)):
        d = os.path.join(root, "refused_default", bn, str(ci))
        write(os.path.join(d, "pion.toml"), toml("rd", "1.0.7"))
        write(os.path.join(d, "src", "a.txt"), "LIBFILE")
        write(os.path.join(d, "src", "main.pion"), tmpl.replace("@", call))
        cas = os.path.join(d, "cas")
        rc, o = run(["check", "--json", d], cas)
        codes = sorted(set(c for c, _, _ in diags(o)))
        if rc == 0 or codes != [code]:
            res.append("%s [%s]: check gave rc %d %r, want only %s" % (bn, cell, rc, diags(o), code))
        rc, o = run(["build", "-D", "K=SECRETDEF", "-o", os.path.join(d, "b" + EXE), d], cas)
        if rc == 0 or os.path.exists(os.path.join(d, "b" + EXE)):
            res.append("%s [%s]: built" % (bn, cell))
        embs = [f for _, _, fs in os.walk(cas) for f in fs if f.endswith(".emb")]
        if embs:
            res.append("%s [%s]: request records %r" % (bn, cell, embs))
    return res
# A builtin's `let` must be declared with exactly the builtin's type: every
# other type the `let` could take (the implicit `dyn Trait` boxing, an
# `Option` around it, a view, an `#into` target, a neighbouring type) is
# `E_TYPE_MISMATCH` on the `let` (its value is that type's static data).
VIEWS = {"String": "StrView", "ImmBytes": "ImmBytesView", "Option[String]": "Option[StrView]"}
NEAR = {"String": "StringBuilder", "ImmBytes": "Bytes", "Option[String]": "Result[String, String]"}
def typed_row(bn):
    name, call, ty, jexpr, jty = [b for b in BUILTINS if b[0] == bn][0]
    d = os.path.join(root, "typed", bn)
    # (`Option` takes type parameters: no user trait impl for it.)
    impls = "".join("impl Greet for %s {\n  fn greet(self : %s) -> String {\n    \"g\"\n  }\n}\n\n" % (t, t) for t in ("String", "ImmBytes"))
    head = ("trait Greet {\n  fn greet(self : Self) -> String\n}\n\n" + impls +
            "struct W {\n  v : %s\n}\n\n#into\nfn W::from_v(v : %s) -> W {\n  W::{ v }\n}\n\n" % (ty, ty))
    lets = [("dyn Greet", "dyn"), ("Option[%s]" % ty, "Option"), (VIEWS[ty], "view"), ("W", "#into"), (NEAR[ty], "near")]
    if ty.startswith("Option["):
        # `Option` takes type parameters, so it has no `Greet` impl: there is
        # no boxing to refuse (the `let` would report the missing impl).
        lets = lets[1:]
    src = head
    want = []
    for t, _ in lets:
        want.append(("E_TYPE_MISMATCH", src.count("\n") + 1, 1))
        src += "let X%d : %s = %s\n" % (len(want), t, call)
    # An unknown declared type: its own diagnostic only, nothing about the builtin.
    unknown_line = src.count("\n") + 1
    src += "let XU : NoSuchType = %s\n" % call
    src += "\npub fn main(world : World) -> Int {\n  0\n}\n"
    write(os.path.join(d, "pion.toml"), toml("typed"))
    write(os.path.join(d, "src", "a.txt"), "a")
    write(os.path.join(d, "src", "main.pion"), src)
    rc, o = run(["check", "--json", d], os.path.join(root, "typed", "cas"))
    got = [g for g in diags(o) if g[1] != unknown_line]
    unk = [l for l, c, code in DIAG.findall(o.replace('\\"', '"')) if int(l) == unknown_line]
    if len(unk) != 1:
        return "%s: unknown declared type gave %d diagnostics: %s" % (bn, len(unk), o[:400])
    return "" if got == sorted(want) else "%s: got %r, want %r" % (bn, got, sorted(want))

# ---- 3. consumers x bad inputs --------------------------------------------------------
# Each bad input sits on line 3 of the file it is in, the builtin at column 18
# (`let X : String = include_str(...)`) or, for the bad position, column 3.
BAD = {
    "missing": ('let X : String = include_str("missing.txt")\n', "E_EMBED_NOT_FOUND", 18),
    "escape": ('let X : String = include_str("../../outside.txt")\n', "E_EMBED_ESCAPE", 18),
    "utf8": ('let X : String = include_str("bad.txt")\n', "E_EMBED_INVALID_UTF8", 18),
    "position": ('fn x() -> String {\n  include_str("ok.txt")\n}\n', "E_EMBED_CONTEXT", 3),
    # An embed error and an unrelated type error on the next line: every
    # consumer reports both, in this order.
    "mixed": ('let X : String = include_str("missing.txt")\nlet Y : Int = "abc"\n', "E_EMBED_NOT_FOUND", 18),
}
def bad_line(kind):
    return 4 if kind == "position" else 3
def bad_fixture(d, kind):
    body = "// bad input\n\n" + BAD[kind][0]
    for pkg in ("bl", "ba"):
        writeb(os.path.join(d, pkg, "src", "bad.txt"), b"\xff\xfe")
        write(os.path.join(d, pkg, "src", "ok.txt"), "ok")
    write(os.path.join(d, "outside.txt"), "o")
    write(os.path.join(d, "bl", "pion.toml"), toml("bl"))
    write(os.path.join(d, "ba", "pion.toml"), toml("ba", "1.0.0", 'bl = { path = "../bl" }\n'))
    return body
CONSUMERS = ["build root", "build dep", "build manifest-less", "build manifest-less wasm32", "run manifest-less", "run root", "test prod", "test _test.pion", "test manifest-less",
             "bench root", "check root", "check dep", "check manifest-less", "check --server root",
             "check --server dep at start", "check --server dep after reload", "lint root", "lint dep",
             "lint manifest-less", "lint _test.pion"]
def consumer_row(cons, kind):
    d = os.path.join(root, "bad", kind, cons.replace(" ", "_").replace(".", "_"))
    body = bad_fixture(d, kind)
    ok_lib = "pub fn word() -> String {\n  \"w\"\n}\n"
    ok_main = 'pub fn main(world : World) -> Int {\n  0\n}\n'
    where = "ba/src/main.pion"
    if cons.endswith("dep") or "dep " in cons:
        write(os.path.join(d, "bl", "src", "lib.pion"), body + ok_lib)
        write(os.path.join(d, "ba", "src", "main.pion"), 'import "bl"\n\n' + ok_main)
        where = "bl/src/lib.pion"
    elif "_test.pion" in cons:
        write(os.path.join(d, "bl", "src", "lib.pion"), ok_lib)
        write(os.path.join(d, "ba", "src", "main.pion"), 'import "bl"\n\n' + ok_main)
        write(os.path.join(d, "ba", "src", "main_test.pion"), body + 'test "t" {\n  debug_assert(true, "t")\n}\n')
        where = "ba/src/main_test.pion"
    elif "manifest-less" in cons:
        write(os.path.join(d, "ml", "main.pion"), body + ok_main)
        writeb(os.path.join(d, "ml", "bad.txt"), b"\xff\xfe")
        write(os.path.join(d, "ml", "ok.txt"), "ok")
        where = "ml/main.pion"
    else:
        write(os.path.join(d, "bl", "src", "lib.pion"), ok_lib)
        write(os.path.join(d, "ba", "src", "main.pion"), 'import "bl"\n\n' + body + ok_main)
        where = "ba/src/main.pion"
    line = bad_line(kind) + (2 if where == "ba/src/main.pion" else 0)
    want = (BAD[kind][1], line, BAD[kind][2])
    cas = os.path.join(root, "bad", "_cas")
    os.makedirs(cas, exist_ok=True)
    app = os.path.join(d, "ba")
    target = os.path.join(d, "ml", "main.pion") if "manifest-less" in cons else app
    if cons.startswith("build manifest-less"):
        # (A single file: the core's single-package entry point.)
        w32 = cons.endswith("wasm32")
        rc, o = run(["build"] + (["--target", "wasm32"] if w32 else []) + ["-o", os.path.join(d, "b" + (".wasm" if w32 else EXE)), target], cas)
    elif cons.startswith("build"):
        rc, o = run(["build", "-o", os.path.join(d, "b" + EXE), app], cas)
    elif cons == "run manifest-less":
        rc, o = run(["run", target], cas)
    elif cons == "run root":
        rc, o = run(["run", app], cas)
    elif cons.startswith("test"):
        rc, o = run(["test", "--json", os.path.join(d, "ml") if "manifest-less" in cons else app], cas)
    elif cons.startswith("bench"):
        rc, o = run(["bench", "--iters", "1", "--samples", "1", app], cas)
    elif cons.startswith("check --server"):
        if cons.endswith("root"):
            req = json.dumps({"id": 1, "files": {"src/main.pion": 'import "bl"\n\n' + body + ok_main}}) + "\n"
            write(os.path.join(d, "ba", "src", "main.pion"), 'import "bl"\n\n' + ok_main)
        elif cons.endswith("reload"):
            # Clean at start, the bad source on disk before `reload`.
            write(os.path.join(d, "bl", "src", "lib.pion"), ok_lib)
            p = subprocess.Popen([pionc, "check", "--server", app], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace", env=dict(os.environ, PION_CACHE_DIR=cas))
            p.stdin.write('{"id":1}\n')
            p.stdin.flush()
            first = p.stdout.readline()
            write(os.path.join(d, "bl", "src", "lib.pion"), body + ok_lib)
            p.stdin.write('{"id":2,"reload":true}\n{"id":3}\n')
            p.stdin.close()
            o = first + p.stdout.read()
            p.wait(timeout=120)
            if diags(first):
                return "%s/%s: clean start reported %r" % (cons, kind, diags(first))
            rc = 1
            req = None
        else:
            req = '{"id":1}\n'
        if req is not None:
            rc, o = run(["check", "--server", app], cas, stdin=req)
    elif cons.startswith("check"):
        rc, o = run(["check", "--json", target], cas)
    else:
        rc, o = run(["lint", "--json", target], cas)
    if kind == "mixed":
        wants = [want, ("E_TYPE_MISMATCH", line + 1, 1)]
        got = []
        for l, c, code in DIAG.findall(o.replace('\\"', '"')):
            if (code, int(l), int(c)) not in got:
                got.append((code, int(l), int(c)))
        if got != wants:
            return "%s / %s: got %r, want %r in this order: %s" % (cons, kind, got, wants, o[:300])
        return ""
    got = [x for x in diags(o) if x[0].startswith("E_EMBED")]
    if got != [want]:
        return "%s / %s: got %r, want %r: %s" % (cons, kind, got, want, o[:300])
    return ""
CASES = [(c, k) for c in CONSUMERS for k in BAD]
total = len(CASES)
if SAMPLE:
    kinds = list(BAD)
    CASES = [(c, kinds[i % len(kinds)]) for i, c in enumerate(CONSUMERS)]

# ---- 3a. a program without builtins: the type checker's diagnostics as they were --------
# Expected list produced by `main`'s compiler (before compile-time builtins)
# on this source: same fields, same order (not sorted by position).
NOB_SRC = 'pub fn early() -> Int { "wrong" }\npub fn late(x : Unknown) -> Int { 0 }\npub fn main(world : World) -> Int { 0 }\n'
NOB_WANT = [[2, 17, "E_TYPE_MISMATCH", "unknown type `Unknown`", "defined type", "Unknown", "declare `Unknown` or check its spelling"],
            [1, 1, "E_TYPE_MISMATCH", "function `early` body type does not match declared return type", "Int", "String", "return a value of type `Int`, or declare that `early` (1:19) returns `String`"]]
def nob_row(cell):
    d = os.path.join(root, "nob", cell.replace(" ", "_"))
    write(os.path.join(d, "main.pion"), NOB_SRC)
    w32 = ["--target", "wasm32"] if "wasm32" in cell else []
    if cell.startswith("check"):
        rc, o = run(["check", "--json"] + w32 + [os.path.join(d, "main.pion")], os.path.join(d, "cas"))
    else:
        rc, o = run(["build"] + w32 + ["-o", os.path.join(d, "b" + (".wasm" if w32 else EXE)), os.path.join(d, "main.pion")], os.path.join(d, "cas"))
    try:
        got = [[x[k] for k in ("line", "col", "code", "message", "expected", "found", "fixit")] for x in json.loads(o[o.index("{"):])["diagnostics"]]
    except Exception:
        got = o[:300]
    return "" if rc != 0 and got == NOB_WANT else "%s: rc %d, got %r, want %r" % (cell, rc, got, NOB_WANT)
NOB_CELLS = ["check", "check wasm32", "build", "build wasm32"]
count("without builtins", 0 if SAMPLE else len(NOB_CELLS), len(NOB_CELLS))
if SAMPLE:
    NOB_CELLS = []

# ---- 3b. warm and parallel: the same diagnostics -----------------------------------------
# Two independent members embed a file each; both files go missing. Every
# consumer reports the same diagnostics cold and warm (after a green run,
# when its recorded requests are resolved before type checking), serial and
# with two jobs (both members dispatchable at once).
FDIAG = re.compile(r'"file":"([^"]*)","line":(\d+),"col":(\d+),"code":"(E_[A-Z0-9_]+)"')
def fdiags(out):
    got = set()
    for f, l, c, code in FDIAG.findall(out.replace('\\"', '"')):
        got.add((code, os.path.basename(os.path.dirname(os.path.dirname(f.replace("\\\\", "/").replace("\\", "/")))), int(l), int(c)))
    return sorted(got)
def twin_fixture(d):
    for m in ("m1", "m2"):
        write(os.path.join(d, m, "pion.toml"), toml(m))
        write(os.path.join(d, m, "src", "w.txt"), m)
        write(os.path.join(d, m, "src", "lib.pion"), 'let W : String = include_str("w.txt")\n\npub fn w() -> String {\n  W\n}\n')
    write(os.path.join(d, "app", "pion.toml"), toml("app", "1.0.0", 'm1 = { path = "../m1" }\nm2 = { path = "../m2" }\n'))
    write(os.path.join(d, "app", "src", "main.pion"), 'import "m1"\nimport "m2"\n\npub fn main(world : World) -> Int {\n  io_println(world, m1::w() + m2::w())\n  0\n}\n\nbench "b" {\n  if m1::w() != "m1" {\n    panic("b")\n  }\n}\n')
    write(os.path.join(d, "app", "src", "main_test.pion"), 'import "m1"\n\ntest "t" {\n  debug_assert(m1::w() == "m1", "t")\n}\n')
def twin_break(d):
    for m in ("m1", "m2"):
        os.replace(os.path.join(d, m, "src", "w.txt"), os.path.join(d, m, "src", "gone.txt"))
TWIN = {"check": True, "build": True, "test": True, "bench": False, "lint": False, "check --server": False}
def twin_cmd(cons, d, cas, jobs):
    app = os.path.join(d, "app")
    j = ["--jobs", str(jobs)] if TWIN[cons] else []
    if cons == "check":
        return run(["check", "--json"] + j + [app], cas)
    if cons == "build":
        return run(["build"] + j + ["-o", os.path.join(d, "b" + EXE), app], cas)
    if cons == "test":
        return run(["test", "--json"] + j + [app], cas)
    if cons == "bench":
        return run(["bench", "--iters", "1", "--samples", "1", app], cas)
    if cons == "lint":
        return run(["lint", "--json", app], cas)
    return run(["check", "--server", app], cas, stdin='{"id":1}\n')
def twin_row(cons, warm, jobs):
    d = os.path.join(root, "twin", "%s_%s_%d" % (cons.replace(" ", "_"), "warm" if warm else "cold", jobs))
    twin_fixture(d)
    cas = os.path.join(d, "cas")
    if warm:
        rc, o = twin_cmd(cons, d, cas, jobs)
        if cons == "check --server":
            rc = 0 if '"diagnostics":[]' in o else 1
        if rc != 0:
            return None, "green run failed: " + o[:300]
    twin_break(d)
    rc, o = twin_cmd(cons, d, cas, jobs)
    return fdiags(o), ""
# `check`, `lint` and `check --server` report every package; `build`,
# `test` and `bench` stop at the first package that fails, in dependency
# order (`m1`), with one job or two.
TWIN_BOTH = [("E_EMBED_NOT_FOUND", "m1", 1, 18), ("E_EMBED_NOT_FOUND", "m2", 1, 18)]
TWIN_WANT = {"check": TWIN_BOTH, "lint": TWIN_BOTH, "check --server": TWIN_BOTH,
             "build": TWIN_BOTH[:1], "test": TWIN_BOTH[:1], "bench": TWIN_BOTH[:1]}
TROWS = [(c, w, j) for c in TWIN for w in (False, True) for j in ((1, 2) if TWIN[c] else (1,))]

# ---- 11. a) cache order -------------------------------------------------------------
LIB = 'let WORD : String = include_str("dep.txt")\nlet VER : String = pkg_version()\n\npub fn word() -> String {\n  WORD\n}\n\npub fn ver() -> String {\n  VER\n}\n'
def app_src(want):
    return ('import "xl"\n\npub fn main(world : World) -> Int {\n  io_println(world, xl::word() + " " + xl::ver())\n  0\n}\n\n'
            'bench "w" {\n  if xl::word() != "%s" {\n    panic("bench sees %s")\n  }\n}\n' % (want, want))
def app_test(want):
    return 'import "xl"\n\ntest "w" {\n  debug_assert(xl::word() == "%s", "test sees %s")\n}\n' % (want, want)
STATES = {
    # state: (file before A, file before B)
    "missing": (None, None),
    "deleted": ("one", None),
    "changed": ("one", "two"),
}
def fixture(d, state):
    before, after = STATES[state]
    want = after if after is not None else "one"
    write(os.path.join(d, "xl", "pion.toml"), toml("xl", "3.0.0"))
    write(os.path.join(d, "xl", "src", "lib.pion"), LIB)
    write(os.path.join(d, "xa", "pion.toml"), toml("xa", "9.0.0", 'xl = { path = "../xl" }\n'))
    write(os.path.join(d, "xa", "src", "main.pion"), app_src(want))
    write(os.path.join(d, "xa", "src", "main_test.pion"), app_test(want))
    if before is not None:
        write(os.path.join(d, "xl", "src", "dep.txt"), before)
def to_b_state(d, state):
    dep = os.path.join(d, "xl", "src", "dep.txt")
    after = STATES[state][1]
    if after is None:
        if os.path.exists(dep):
            os.remove(dep)
    else:
        write(dep, after)
CODE = re.compile(r"\b([EL]_[A-Z0-9_]+)\b")
CMDS = ["check", "check --server", "lint", "build", "test", "bench"]
def do(cmd, d, cas):
    app = os.path.join(d, "xa")
    if cmd == "check":
        rc, out = run(["check", "--json", app], cas)
    elif cmd == "check --server":
        rc, out = run(["check", "--server", app], cas, stdin='{"id":1}\n')
        try:
            out = json.dumps(json.loads(out.splitlines()[0])["diagnostics"])
        except Exception:
            pass
    elif cmd == "lint":
        rc, out = run(["lint", "--json", app], cas)
    elif cmd == "build":
        exe = os.path.join(d, "xa_bin" + EXE)
        if os.path.exists(exe):
            os.remove(exe)
        rc, out = run(["build", "-o", exe, app], cas)
        if rc == 0:
            rr, so = exe_out(exe)
            out = "RUN[%d]%s" % (rr, so)
    elif cmd == "test":
        rc, out = run(["test", app], cas)
    else:
        rc, out = run(["bench", "--iters", "1", "--samples", "1", app], cas)
    codes = sorted(set(CODE.findall(out)))
    keep = out if out.startswith("RUN[") else ""
    return (rc != 0, codes, keep)
def fresh(b, state):
    d = os.path.join(root, "fresh", state, b.replace(" ", "_"))
    fixture(d, state)
    to_b_state(d, state)
    return do(b, d, os.path.join(d, "cas"))
def after(a, state, bs):
    # A once; then each B on its own hardlinked copy of the cache A left (same paths).
    # CAS publishes files atomically via temp-file + rename, so hardlinks stay isolated
    # while skipping byte copies and per-iteration rmtree calls.
    d = os.path.join(root, "pair", state, a.replace(" ", "_"))
    fixture(d, state)
    cas = os.path.join(d, "cas")
    do(a, d, cas)
    to_b_state(d, state)
    snap = os.path.join(d, "cas_after_a")
    if os.path.isdir(cas):
        os.rename(cas, snap)
    got = {}
    for bi, b in enumerate(bs):
        cas_b = os.path.join(d, "cas_b%d" % bi)
        if os.path.isdir(snap):
            shutil.copytree(snap, cas_b, copy_function=_link_or_copy)
        got[b] = do(b, d, cas_b)
    return got
PLAN = {(a, st): CMDS for a in CMDS for st in STATES}
if SAMPLE:
    PLAN = {
        ("lint", "deleted"): ["check", "check --server"],
        ("check --server", "deleted"): ["check", "lint"],
        ("check", "changed"): ["build", "test"],
        ("build", "changed"): ["test", "bench"],
        ("test", "missing"): ["bench", "build"],
        ("bench", "deleted"): ["lint", "build"],
    }
CACHE_NEED = sorted({(b, st) for (a, st), bs in PLAN.items() for b in bs})

# ---- 11. b) two processes, one cold cache ---------------------------------------------
def run_conc():
    d = os.path.join(root, "conc")
    fixture(d, "changed")
    to_b_state(d, "changed")
    cas = os.path.join(d, "cas")
    seed_ccver(cas)
    env = dict(os.environ, PION_CACHE_DIR=cas)
    errs = []
    procs = []
    for i in range(2):
        procs.append(subprocess.Popen([pionc, "build", "-o", os.path.join(d, "c%d%s" % (i, EXE)), os.path.join(d, "xa")], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace"))
    procs.append(subprocess.Popen([pionc, "check", os.path.join(d, "xa")], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace"))
    for p in procs:
        out = p.communicate(timeout=300)[0]
        if p.returncode != 0:
            errs.append("concurrent build/check failed: %s" % out)
    for i in range(2):
        rr, so = exe_out(os.path.join(d, "c%d%s" % (i, EXE)))
        if so != "two 3.0.0\n":
            errs.append("concurrent build %d printed %r" % (i, so))
    diag = os.path.join(d, "diag.json")
    rc, out = run(["build", "--diag-compile=" + diag, "-o", os.path.join(d, "c2" + EXE), os.path.join(d, "xa")], cas)
    c = json.load(open(diag))["cas"]
    if rc != 0 or c["miss"] != 0:
        errs.append("after two concurrent builds: rc %d, hit/miss %d/%d" % (rc, c["hit"], c["miss"]))
    return errs

# ---- 11. d) same content in two packages ------------------------------------------------
DUP_DIR = os.path.join(root, "dup")
DUP_BLOB = bytes(range(256)) * 32
for pkg in ("dl", "da"):
    writeb(os.path.join(DUP_DIR, pkg, "src", "sample"), DUP_BLOB)
write(os.path.join(DUP_DIR, "dl", "pion.toml"), toml("dl", "0.1.0"))
write(os.path.join(DUP_DIR, "dl", "src", "lib.pion"), 'let S : ImmBytes = include_bytes("sample")\n\npub fn count() -> Int {\n  S.length()\n}\n')
write(os.path.join(DUP_DIR, "da", "pion.toml"), toml("da", "0.1.0", 'dl = { path = "../dl" }\n'))
write(os.path.join(DUP_DIR, "da", "src", "main.pion"), 'import "dl"\n\nlet S : ImmBytes = include_bytes("sample")\n\npub fn main(world : World) -> Int {\n  io_println(world, (dl::count() + S[300].to_int()).to_string())\n  0\n}\n\nbench "count" {\n  if dl::count() != S.length() {\n    panic("bench")\n  }\n}\n')
write(os.path.join(DUP_DIR, "da", "src", "main_test.pion"), 'test "same" {\n  debug_assert(dl::count() == S.length(), "eq")\n}\n')
DUP_APP = os.path.join(DUP_DIR, "da")
DUP_WANT = str(len(DUP_BLOB) + 44)
targets = [[]] + ([["--target", "wasm32"]] if have_node else [])
def run_dup(t):
    errs = []
    tn = "wasm32" if t else "native"
    cas = os.path.join(DUP_DIR, "cas_" + tn)
    out_bin = os.path.join(DUP_DIR, "da_" + tn + (".wasm" if t else EXE))
    rc, out = run(["build"] + t + ["-o", out_bin, DUP_APP], cas)
    if rc != 0:
        errs.append("dup %s build: %s" % (tn, out))
    else:
        rr, so = exe_out(out_bin)
        if so.strip() != DUP_WANT:
            errs.append("dup %s build printed %r" % (tn, so))
    rc, out = run(["run"] + t + [DUP_APP], cas)
    if rc != 0 or out.replace("\r", "").strip().splitlines()[-1:] != [DUP_WANT]:
        errs.append("dup %s run: %s" % (tn, out))
    rc, out = run(["test"] + t + [DUP_APP], cas)
    if rc != 0:
        errs.append("dup %s test: %s" % (tn, out))
    rc, out = run(["bench", "--iters", "1", "--samples", "1"] + t + [DUP_APP], cas)
    if rc != 0:
        errs.append("dup %s bench: %s" % (tn, out))
    return errs
# ---- 11. e) whose version: an executable and its library ---------------------------------
# `pkg_version()` reads the version of the package that writes the call: an
# executable (`relman` 2.0.0) reads its own and hands it to its library
# (`relcore` 1.0.0), whose own `pkg_version()` stays 1.0.0. Bumping only the
# executable's version rebuilds the executable and leaves the library a hit.
RELVER_DIR = os.path.join(root, "relver")
def run_relver(t):
    errs = []
    tn = "wasm32" if t else "native"
    d = os.path.join(RELVER_DIR, tn)
    write(os.path.join(d, "relcore", "pion.toml"), toml("relcore", "1.0.0"))
    write(os.path.join(d, "relcore", "src", "lib.pion"), 'let V : String = pkg_version()\n\npub fn version_line(version : String) -> String {\n  "relman " + version\n}\n\npub fn core_version() -> String {\n  V\n}\n')
    write(os.path.join(d, "relman", "src", "main.pion"), 'import "relcore"\n\nlet VERSION : String = pkg_version()\n\npub fn main(world : World) -> Int {\n  let argv = world_args(world)\n  if argv.length() == 2 && argv[1] == "--version" {\n    io_println(world, relcore::version_line(VERSION))\n    io_println(world, "core " + relcore::core_version())\n    return 0\n  }\n  2\n}\n')
    cas = os.path.join(d, "cas")
    for step, ver in enumerate(("2.0.0", "2.0.1")):
        write(os.path.join(d, "relman", "pion.toml"), toml("relman", ver, 'relcore = { path = "../relcore" }\n'))
        out_bin = os.path.join(d, "relman_%s_%d%s" % (tn, step, ".wasm" if t else EXE))
        dg = os.path.join(d, "diag_%s_%d.json" % (tn, step))
        rc, out = run(["build"] + t + ["--diag-compile=" + dg, "-o", out_bin, os.path.join(d, "relman")], cas)
        if rc != 0:
            errs.append("relman %s %s build: %s" % (tn, ver, out[:600]))
            break
        cmd = (["node", wasm_rt, out_bin] if t else [out_bin]) + ["--version"]
        r = subprocess.run(cmd, capture_output=True, encoding="utf-8", errors="replace", timeout=120)
        got = r.stdout.replace("\r", "")
        if r.returncode != 0 or got != "relman %s\ncore 1.0.0\n" % ver:
            errs.append("relman %s %s --version printed %r (rc %d)" % (tn, ver, got, r.returncode))
        c = unit_diag(dg)
        want_cas = (0, 2) if step == 0 else (1, 1)
        if (c.get("hit"), c.get("miss")) != want_cas:
            errs.append("relman %s %s: cache hit/miss %r, want %r (only relman rebuilds)" % (tn, ver, c, want_cas))
    return errs

# Submit heaviest futures first (LPT) so long serial chains do not land on the tail on 3-4 core hosts.
CACHE_PAIR_FUTS = {k: POOL.submit(after, k[0], k[1], bs) for k, bs in PLAN.items()}
DUP_FUTS = [POOL.submit(run_dup, t) for t in targets]
RELVER_FUTS = [POOL.submit(run_relver, t) for t in targets]
ACCEPT_FUTS = [(nm, POOL.submit(accept_row, nm)) for nm in ACCEPT]
REFUSED_FUTS = [POOL.submit(refused_row, bn) for bn in REFUSED_NAMES]
REFUSED_DEFAULT_FUTS = [POOL.submit(refused_default_row, bn) for bn in REFUSED_NAMES]
TWIN_FUTS = {a: POOL.submit(lambda args: twin_row(*args), a) for a in TROWS}
CACHE_BASE_FUTS = {k: POOL.submit(fresh, *k) for k in CACHE_NEED}
CONC_FUT = POOL.submit(run_conc)
CONSUMER_FUTS = [POOL.submit(lambda a: consumer_row(*a), c) for c in CASES]
TYPED_FUTS = [POOL.submit(typed_row, bn) for bn in REFUSED_NAMES]
NOB_FUTS = [POOL.submit(nob_row, c) for c in NOB_CELLS]

try:
    for nm, fut in ACCEPT_FUTS:
        e = fut.result()
        if e:
            errors.append("accept [%s]: %s" % (nm, e))
    print("embed_build_info accepted: %d pipeline rows x 4 builtins%s" % (len(ACCEPT), "" if have_node else " (Wasm32 rows skipped: node not found)"))

    for fut in REFUSED_FUTS:
        errors.extend(fut.result())
    count("refused positions", 0 if SAMPLE else len(BUILTINS), len(BUILTINS))
    print("embed_build_info refused: 9 positions x %d builtins" % (0 if SAMPLE else len(BUILTINS)))

    for fut in REFUSED_DEFAULT_FUTS:
        errors.extend(fut.result())
    count("refused defaults", 0 if SAMPLE else len(BUILTINS), len(BUILTINS))
    print("embed_build_info refused defaults: %d cells x %d builtins x {check, build}" % (len(refused_default_cells("x", "String")), 0 if SAMPLE else len(BUILTINS)))

    for fut in TYPED_FUTS:
        e = fut.result()
        if e:
            errors.append("typed let " + e)
    count("refused types", 0 if SAMPLE else len(BUILTINS), len(BUILTINS))
    print("embed_build_info refused types: 5 declared types (4 for an `Option` builtin) + an unknown one x %d builtins" % (0 if SAMPLE else len(BUILTINS)))

    for fut in CONSUMER_FUTS:
        e = fut.result()
        if e:
            errors.append("consumer " + e)
    count("consumers x bad inputs", len(CASES), total)
    print("embed_build_info consumers x bad inputs: %d of %d rows" % (len(CASES), total))

    for fut in NOB_FUTS:
        e = fut.result()
        if e:
            errors.append("no builtins " + e)
    print("embed_build_info a program without builtins reports as before: %s" % (", ".join(NOB_CELLS) or "none run"))

    got = {k: v.result() for k, v in TWIN_FUTS.items()}
    for c in TWIN:
        seen = {}
        for (cc, w, j), (g, e) in got.items():
            if cc != c:
                continue
            if e:
                errors.append("warm/parallel %s (%s, --jobs %d): %s" % (c, "warm" if w else "cold", j, e))
            seen[(w, j)] = g
        want = TWIN_WANT[c]
        if any(v != want for v in seen.values()):
            errors.append("warm/parallel %s: %r, want %r in every mode" % (c, seen, want))
    print("embed_build_info warm and parallel: %d rows" % len(TROWS))

    base = {k: v.result() for k, v in CACHE_BASE_FUTS.items()}
    for (a, st), fut in CACHE_PAIR_FUTS.items():
        for b, got_row in fut.result().items():
            if got_row != base[(b, st)]:
                errors.append("cache order %s: %s then %s gave %r, %s alone %r" % (st, a, b, got_row, b, base[(b, st)]))
    for b in CMDS:
        for st in ("missing", "deleted"):
            if (b, st) not in base:
                continue
            failed, codes, _ = base[(b, st)]
            if b == "check --server":
                failed = codes != []
            if not failed or (b != "check --server" and "E_EMBED_NOT_FOUND" not in codes):
                errors.append("%s with the embedded file %s: %r" % (b, st, base[(b, st)]))
        if (b, "changed") in base and base[(b, "changed")][0]:
            errors.append("%s after the change failed: %r" % (b, base[(b, "changed")]))
    if ("build", "changed") in base and base[("build", "changed")][2] != "RUN[0]two 3.0.0\n":
        errors.append("build after the change printed %r" % (base[("build", "changed")][2],))
    count("cache order", sum(len(v) for v in PLAN.values()), len(CMDS) ** 2 * len(STATES))
    print("embed_build_info cache-order matrix: %d of %d (A, B, state) rows" % (sum(len(v) for v in PLAN.values()), len(CMDS) ** 2 * len(STATES)))

    errors.extend(CONC_FUT.result())
    print("embed_build_info concurrent processes ok")

    for fut in DUP_FUTS:
        errors.extend(fut.result())
    print("embed_build_info same content in two packages: %s" % ", ".join("wasm32" if t else "native" for t in targets))

    for fut in RELVER_FUTS:
        errors.extend(fut.result())
    print("embed_build_info whose version (executable 2.0.0 -> 2.0.1, library 1.0.0): %s" % ", ".join("wasm32" if t else "native" for t in targets))
finally:
    POOL.shutdown(wait=True)

if SAMPLE:
    for k, (a, b) in sorted(rows.items()):
        print("SAMPLE: embed_build_info %s: ran %d / %d rows" % (k, a, b))
if errors:
    for e in errors:
        print("  " + e, file=sys.stderr)
    sys.exit(1)
PY
PY_PID=$!

# --- 4.-11.: run in one Python process (zero MSYS2 bash forks), beside tables ---
python3 -SE "$CHECKS_PY" run_4_to_11 "$PY_TMP" "$PY_PIONC" "$SYMLINKS" "$FIFO_OK" "$HAVE_NODE" "$PY_WASM_RT" || fail "sections 4.-11."

# --- 1.-3. and 11. a)-d): join the tables --------------------------------------------------
if wait "$PY_PID"; then
  cat "$TMP_DIR/tables.log"
else
  cat "$TMP_DIR/tables.log" >&2
  PY_PID=""
  fail "tables"
fi
PY_PID=""

# --- 12. negative-lock cold CAS parallel K1 handoff (fork pool + subprocess workers) ---
python3 -S - "$PY_PIONC" "$PY_TMP" <<'PY' || fail "negative-lock parallel K1 handoff"
import glob, json, os, shutil, subprocess, sys

pionc, tmp = sys.argv[1], sys.argv[2]
EXE = ".exe" if os.name == "nt" else ""
root = os.path.join(tmp, "neg_lock_par")
pad = "".join(f"// pad line {i:03d}: keep package source bytes well above 2048\n" for i in range(45))

def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="\n") as f:
        f.write(text)

def writeb(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)

def toml(name, deps=""):
    return f'[package]\nname = "{name}"\nversion = "1.0.0"\n' + (f"\n[dependencies]\n{deps}" if deps else "")

def seed_ccver(cas):
    seed = os.environ.get("PION_E2E_CCVER_SEED", "")
    if not (seed and os.path.isdir(seed)):
        return
    dst = os.path.join(cas, "ccver")
    if os.path.isdir(dst):
        return
    os.makedirs(dst, exist_ok=True)
    for fn in os.listdir(seed):
        sp = os.path.join(seed, fn)
        dp = os.path.join(dst, fn)
        if os.path.isfile(sp) and not os.path.exists(dp):
            try:
                os.link(sp, dp)
            except OSError:
                shutil.copy2(sp, dp)

for m, txt, raw in [("p1", "alpha-embed", b"\x00\x01P1"), ("p2", "beta-embed", b"\x02\x03P2")]:
    write(os.path.join(root, m, "pion.toml"), toml(m))
    write(os.path.join(root, m, "src", f"{m}.txt"), txt)
    writeb(os.path.join(root, m, "src", f"{m}.bin"), raw)
    write(
        os.path.join(root, m, "src", "lib.pion"),
        pad
        + f'let TXT : String = include_str("{m}.txt")\n'
        + f'let RAW : ImmBytes = include_bytes("{m}.bin")\n'
        + 'pub fn embed_val() -> String {\n  TXT + ":" + RAW.length().to_string()\n}\n',
    )

app = os.path.join(root, "app")
write(os.path.join(app, "pion.toml"), toml("app", 'p1 = { path = "../p1" }\np2 = { path = "../p2" }\n'))
write(
    os.path.join(app, "src", "main.pion"),
    'import "p1"\nimport "p2"\n\npub fn main(world : World) -> Int {\n  io_println(world, p1::embed_val() + "|" + p2::embed_val())\n  0\n}\n',
)

modes = [("subproc", {"PION_NO_FORK_EMIT": "1", "PION_WS_PAR_MIN_PKG_BYTES": "0"})]
if os.name != "nt":
    modes.insert(0, ("fork", {}))

for mode_name, extra in modes:
    cas = os.path.join(root, f"cas_{mode_name}")
    os.makedirs(cas, exist_ok=True)
    seed_ccver(cas)
    # Block only cache/pins with a regular file so pin.lock_handle < 0 while
    # the rest of the CAS remains writable.
    with open(os.path.join(cas, "pins"), "w", newline="\n") as f:
        f.write("not-a-dir\n")
    out = os.path.join(root, f"bin_{mode_name}{EXE}")
    diag = os.path.join(root, f"diag_{mode_name}.json")
    env = dict(os.environ, PION_CACHE_DIR=cas, PION_STRICT_PARALLEL="1")
    for k in ("PION_NO_FORK_EMIT", "PION_WS_PAR_MIN_PKG_BYTES", "PION_WS_PAR_MAX_ANC_BYTES", "PION_TEST_WS_PRE_PUBLISH_BARRIER"):
        env.pop(k, None)
    env.update(extra)
    p = subprocess.run(
        [pionc, "build", "--jobs", "2", f"--diag-compile={diag}", "-o", out, app],
        capture_output=True, encoding="utf-8", errors="replace", env=env, timeout=300,
    )
    if p.returncode != 0:
        raise SystemExit(f"{mode_name}: build failed rc={p.returncode}: {p.stdout}{p.stderr}")
    run_p = subprocess.run([out], capture_output=True, encoding="utf-8", errors="replace", timeout=120)
    got = run_p.stdout.replace("\r", "")
    want = "alpha-embed:4|beta-embed:4\n"
    if run_p.returncode != 0 or got != want:
        raise SystemExit(f"{mode_name}: run rc={run_p.returncode} got={got!r} want={want!r}")
    embs = glob.glob(os.path.join(cas, "obj", "*.emb"))
    if embs:
        raise SystemExit(f"{mode_name}: negative-lock wrote shared .emb files: {embs!r}")
    diag_obj = json.load(open(diag, encoding="utf-8"))
    ws_mode = json.dumps(diag_obj)
    expect_mode = "ws_fork_pool" if mode_name == "fork" else "ws_workers"
    if expect_mode not in ws_mode:
        raise SystemExit(f"{mode_name}: expected {expect_mode} in diag, got {ws_mode[:400]}")

print("embed_build_info negative-lock cold CAS parallel K1 handoff: " + ", ".join(m for m, _ in modes))
PY

# --- 12b. positive-lock tight-quota parallel K1 handoff (fork pool + subprocess workers) ---
if [ "$FIFO_OK" = 1 ]; then
python3 -S - "$PY_PIONC" "$PY_TMP" <<'PY' || fail "positive-lock tight-quota parallel K1 handoff"
import glob, json, os, select, shutil, subprocess, sys, threading, time

pionc, tmp = sys.argv[1], sys.argv[2]
EXE = ".exe" if os.name == "nt" else ""
root = os.path.join(tmp, "pos_lock_quota_par")
pad = "".join(f"// pad line {i:03d}: keep package source bytes well above 2048\n" for i in range(20))

def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="\n") as f:
        f.write(text)

def toml(name, deps=""):
    return f'[package]\nname = "{name}"\nversion = "1.0.0"\n' + (f"\n[dependencies]\n{deps}" if deps else "")

def seed_ccver(cas):
    seed = os.environ.get("PION_E2E_CCVER_SEED", "")
    if not (seed and os.path.isdir(seed)):
        return
    dst = os.path.join(cas, "ccver")
    if os.path.isdir(dst):
        return
    os.makedirs(dst, exist_ok=True)
    for fn in os.listdir(seed):
        sp = os.path.join(seed, fn)
        dp = os.path.join(dst, fn)
        if os.path.isfile(sp) and not os.path.exists(dp):
            try:
                os.link(sp, dp)
            except OSError:
                shutil.copy2(sp, dp)

N_ITEMS = 24
expected_parts = []
for m in ("q1", "q2"):
    write(os.path.join(root, m, "pion.toml"), toml(m))
    lets = []
    names = []
    total_len = 0
    for i in range(N_ITEMS):
        fname = f"embed_item_{i:02d}_padding_name.txt"
        val = f"{m}_{i:02d}"
        write(os.path.join(root, m, "src", fname), val)
        lets.append(f'let S{i:02d} : String = include_str("{fname}")')
        names.append(f"S{i:02d}")
        total_len += len(val)
    expected_parts.append(f"{m}_00:{m}_{N_ITEMS - 1:02d}:{total_len}")
    items_csv = ", ".join(names)
    lib = (
        pad
        + "\n".join(lets)
        + "\n\npub fn embed_val() -> String {\n"
        + f"  let items : Array[String] = [{items_csv}]\n"
        + "  let mut n = 0\n"
        + "  for s in items {\n"
        + "    n = n + s.length()\n"
        + "  }\n"
        + '  items[0] + ":" + items[items.length() - 1] + ":" + n.to_string()\n'
        + "}\n"
    )
    write(os.path.join(root, m, "src", "lib.pion"), lib)

app = os.path.join(root, "app")
write(os.path.join(app, "pion.toml"), toml("app", 'q1 = { path = "../q1" }\nq2 = { path = "../q2" }\n'))
write(
    os.path.join(app, "src", "main.pion"),
    'import "q1"\nimport "q2"\n\npub fn main(world : World) -> Int {\n  io_println(world, q1::embed_val() + "|" + q2::embed_val())\n  0\n}\n',
)
want = "|".join(expected_parts) + "\n"

modes = [
    ("fork", {}),
    ("subproc", {"PION_NO_FORK_EMIT": "1", "PION_WS_PAR_MIN_PKG_BYTES": "0"}),
]

for mode_name, extra in modes:
    cas = os.path.join(root, f"cas_{mode_name}")
    bdir = os.path.join(root, f"barrier_{mode_name}")
    os.makedirs(cas, exist_ok=True)
    seed_ccver(cas)
    os.makedirs(bdir, exist_ok=True)
    ready_fifo = os.path.join(bdir, "ready.fifo")
    release_fifo = os.path.join(bdir, "release.fifo")
    os.mkfifo(ready_fifo)
    os.mkfifo(release_fifo)

    out = os.path.join(root, f"bin_{mode_name}{EXE}")
    diag = os.path.join(root, f"diag_{mode_name}.json")
    env = dict(
        os.environ,
        PION_CACHE_DIR=cas,
        PION_CACHE_MAX_KB="1",
        PION_STRICT_PARALLEL="1",
        PION_TEST_CAS_SF_EMB_PAUSE=bdir,
    )
    for k in ("PION_NO_FORK_EMIT", "PION_WS_PAR_MIN_PKG_BYTES", "PION_WS_PAR_MAX_ANC_BYTES", "PION_TEST_WS_PRE_PUBLISH_BARRIER"):
        env.pop(k, None)
    env.update(extra)

    ready_fd = os.open(ready_fifo, os.O_RDWR)
    stop_evt = threading.Event()
    release_evt = threading.Event()

    def unblocker():
        release_evt.wait()
        while not stop_evt.is_set():
            fd = -1
            try:
                fd = os.open(release_fifo, os.O_WRONLY)
                os.write(fd, b"go\n")
            except OSError:
                pass
            finally:
                if fd >= 0:
                    try:
                        os.close(fd)
                    except OSError:
                        pass

    t = threading.Thread(target=unblocker, daemon=True)
    t.start()

    p = subprocess.Popen(
        [pionc, "build", "--jobs", "2", f"--diag-compile={diag}", "-o", out, app],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", errors="replace", env=env,
    )
    try:
        buf = b""
        ready_lines = []
        deadline = time.monotonic() + 60.0
        while len(ready_lines) < 2:
            if p.poll() is not None:
                early_out, early_err = p.communicate(timeout=10)
                raise SystemExit(
                    f"{mode_name}: build exited early rc={p.returncode} before 2 workers reached ready.fifo "
                    f"(got {ready_lines!r}): {early_out}{early_err}"
                )
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise SystemExit(f"{mode_name}: timed out waiting for 2 workers at ready.fifo (got {ready_lines!r})")
            r, _, _ = select.select([ready_fd], [], [], min(rem, 0.5))
            if not r:
                continue
            chunk = os.read(ready_fd, 4096)
            if chunk:
                buf += chunk
                while b"\n" in buf:
                    ln, buf = buf.split(b"\n", 1)
                    if ln:
                        ready_lines.append(ln.decode("utf-8", "replace"))
        embs_at_barrier = sorted(glob.glob(os.path.join(cas, "obj", "*.emb")))
        if len(embs_at_barrier) != 1:
            raise SystemExit(f"{mode_name}: expected 1 .emb at barrier (eviction premise), got {embs_at_barrier!r}")
        release_evt.set()
        stdout, stderr = p.communicate(timeout=300)
    finally:
        # 1. Release any worker blocked on release.fifo while writer keeps running.
        release_evt.set()
        # 2. Drain/reap this build process before stopping the release writer.
        if p.poll() is None:
            try:
                p.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                p.terminate()
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait(timeout=5)
        # 3. Stop writer thread, wake pending O_WRONLY, join, and close ready_fd.
        stop_evt.set()
        for _ in range(200):
            if not t.is_alive():
                break
            try:
                rfd = os.open(release_fifo, os.O_RDONLY | os.O_NONBLOCK)
                os.close(rfd)
            except OSError:
                pass
            t.join(0.01)
        os.close(ready_fd)

    if p.returncode != 0:
        raise SystemExit(f"{mode_name}: build failed rc={p.returncode}: {stdout}{stderr}")
    run_p = subprocess.run([out], capture_output=True, encoding="utf-8", errors="replace", timeout=120)
    got = run_p.stdout.replace("\r", "")
    if run_p.returncode != 0 or got != want:
        raise SystemExit(f"{mode_name}: run rc={run_p.returncode} got={got!r} want={want!r}")
    diag_obj = json.load(open(diag, encoding="utf-8"))
    ws_mode = json.dumps(diag_obj)
    expect_mode = "ws_fork_pool" if mode_name == "fork" else "ws_workers"
    if expect_mode not in ws_mode:
        raise SystemExit(f"{mode_name}: expected {expect_mode} in diag, got {ws_mode[:400]}")

print("embed_build_info positive-lock tight-quota parallel K1 handoff: fork, subproc")
PY
fi

[ "$HAVE_NODE" = 1 ] || echo "SKIP: embed_build_info Wasm32 rows (node not found)"
echo "embed_build_info: all ok"
