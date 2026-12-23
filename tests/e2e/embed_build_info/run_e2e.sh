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
import concurrent.futures as cf, hashlib, json, os, random, re, shutil, subprocess, sys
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

def run(args, cas, stdin=None, cwd=None, env_extra=None):
    if stopped():
        return 1, "stopped: run_e2e.sh is exiting"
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
ACCEPT_FUTS = [(nm, POOL.submit(accept_row, nm)) for nm in ACCEPT]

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
        ("#verify fn", "#verify\nfn pv(x : Int) -> Int {\n  let _ = @\n  x\n}\n"),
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
REFUSED_FUTS = [POOL.submit(refused_row, bn) for bn in REFUSED_NAMES]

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
REFUSED_DEFAULT_FUTS = [POOL.submit(refused_default_row, bn) for bn in REFUSED_NAMES]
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
TYPED_FUTS = [POOL.submit(typed_row, bn) for bn in REFUSED_NAMES]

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
CONSUMER_FUTS = [POOL.submit(lambda a: consumer_row(*a), c) for c in CASES]

# ---- 3a. a program without builtins: the type checker's diagnostics as they were --------
# Expected list produced by `main`'s compiler (before compile-time builtins)
# on this source: same fields, same order (not sorted by position).
NOB_SRC = 'pub fn early() -> Int { "wrong" }\npub fn late(x : Unknown) -> Int { 0 }\npub fn main(world : World) -> Int { 0 }\n'
NOB_WANT = [[2, 17, "E_TYPE_MISMATCH", "unknown type `Unknown`", "defined type", "Unknown", "declare `Unknown` or check its spelling"],
            [1, 1, "E_TYPE_MISMATCH", "function `early` body type does not match declared return type", "Int", "String", "return a value of type `Int`"]]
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
NOB_FUTS = [POOL.submit(nob_row, c) for c in NOB_CELLS]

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
TWIN_FUTS = {a: POOL.submit(lambda args: twin_row(*args), a) for a in TROWS}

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
def _link_or_copy(src, dst):
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)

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
CACHE_BASE_FUTS = {k: POOL.submit(fresh, *k) for k in CACHE_NEED}
CACHE_PAIR_FUTS = {k: POOL.submit(after, k[0], k[1], bs) for k, bs in PLAN.items()}

# ---- 11. b) two processes, one cold cache ---------------------------------------------
def run_conc():
    d = os.path.join(root, "conc")
    fixture(d, "changed")
    to_b_state(d, "changed")
    cas = os.path.join(d, "cas")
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
CONC_FUT = POOL.submit(run_conc)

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
DUP_FUTS = [POOL.submit(run_dup, t) for t in targets]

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
RELVER_FUTS = [POOL.submit(run_relver, t) for t in targets]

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

# Sections 4.-11. queue their JSON / file checks for `checks.py verify`
# (one process, run before the tables are joined) and read program output
# with builtins.
CR=$(printf '\r')
CHECKS="$TMP_DIR/checks.tsv"
: > "$CHECKS"
check() { # <kind> <args...>: one tab-separated row of CHECKS (paths relative to TMP_DIR)
  _row=$1
  shift
  for _a in "$@"; do _row="$_row	$_a"; done
  printf '%s\n' "$_row" >> "$CHECKS"
}
ok() { check ok "$*"; }
nocr() { # OUT without its CRs
  while :; do
    case $OUT in
      *"$CR"*) OUT=${OUT%%"$CR"*}${OUT#*"$CR"} ;;
      *) break ;;
    esac
  done
}
text_of() { # <file>: OUT = "$(tr -d '\r' < FILE)"
  OUT=
  while IFS= read -r _l || [ -n "$_l" ]; do OUT="$OUT$_l$NL"; done < "$1"
  nocr
  while :; do
    case $OUT in
      *"$NL") OUT=${OUT%"$NL"} ;;
      *) break ;;
    esac
  done
}
first_line() { # <file>: OUT = "$(head -1 FILE | tr -d '\r')"
  OUT=
  IFS= read -r OUT < "$1" || :
  nocr
}
last_line() { # <file>: OUT = "$(tail -1 FILE | tr -d '\r')"
  OUT=
  while IFS= read -r _l || [ -n "$_l" ]; do OUT=$_l; done < "$1"
  nocr
}
prefixed_lines() { # <file> <prefix>: OUT = "$(grep '^PREFIX' FILE | tr -d '\r')"
  OUT=
  while IFS= read -r _l || [ -n "$_l" ]; do
    case $_l in "$2"*) OUT="$OUT$_l$NL" ;; esac
  done < "$1"
  nocr
  OUT=${OUT%"$NL"}
}

# --- 4. path errors --------------------------------------------------------------------
# (checks.py fixtures wrote huge.txt / huge.bin: sparse files over the 16 MiB
# / 256 MiB limits, refused from their size alone.)
E="$TMP_DIR/errpkg"
printf '[package]\nname = "errpkg"\nversion = "9.9.9"\n' > "$E/pion.toml"
printf 'secret' > "$TMP_DIR/outside/s.txt"
printf 'ok' > "$E/src/sub/ok.txt"
printf '\377\376' > "$E/src/bad.txt"
cat > "$E/src/main.pion" <<'EOF'
let C01 : String = include_str("nope.txt")
let C02 : String = include_str("../../outside/s.txt")
let C03 : String = include_str("bad.txt")
let C04 : String = include_str(VERSIONISH)
let C05 : String = include_str("/etc/hosts")
let C06 : String = include_str("sub\\ok.txt")
let C07 : String = include_str("sub/")
let C08 : String = include_str("")
let C09 : String = include_str("sub")
let C10 : String = include_str("C:/Windows/win.ini")
let C11 : String = include_str("C:win.ini")
let C12 : String = include_str("//server/share/x.txt")
let C13 : String = include_str("a\0b")
let C14 : String = include_str(".")
let C15 : String = include_str("../..")
let C16 : String = include_str("huge.txt")
let C17 : ImmBytes = include_bytes("huge.bin")
let C18 : Option[String] = build_define("not a key")
let C19 : String = include_str("sub/ok.txt")
let VERSIONISH : String = "x"

pub fn main(world : World) -> Int {
  io_println(world, C19)
  0
}
EOF
if [ "$SYMLINKS" = "1" ]; then
  ln -s ../../outside/s.txt "$E/src/link.txt"
  ln -s loop_b.txt "$E/src/loop_a.txt"
  ln -s loop_a.txt "$E/src/loop_b.txt"
  printf '\nlet C20 : String = include_str("link.txt")\nlet C21 : String = include_str("loop_a.txt")\n' >> "$E/src/main.pion"
fi
set +e
"$PIONC" check --json "$E" > "$TMP_DIR/errpkg.json"
set -e
WANT="E_EMBED_NOT_FOUND,E_EMBED_ESCAPE,E_EMBED_INVALID_UTF8,E_EMBED_ARG,E_EMBED_ESCAPE,E_EMBED_PATH,E_EMBED_NOT_FILE,E_EMBED_PATH,E_EMBED_NOT_FILE"
WANT="$WANT,E_EMBED_ESCAPE,E_EMBED_ESCAPE,E_EMBED_ESCAPE,E_EMBED_PATH,E_EMBED_NOT_FILE,E_EMBED_ESCAPE,E_EMBED_TOO_LARGE,E_EMBED_TOO_LARGE,E_EMBED_ARG"
[ "$SYMLINKS" = "1" ] && WANT="$WANT,E_EMBED_ESCAPE,E_EMBED_NOT_FOUND"
check codes errpkg.json "$WANT"
[ "$SYMLINKS" = "1" ] || echo "SKIP: embed_build_info symlink escape (no symlinks)"
check shape errpkg.json
# The include_str limit holds after include_bytes read the same file (cap/big.txt).
printf 'let B : ImmBytes = include_bytes("big.txt")\nlet S : String = include_str("big.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, S + B.length().to_string())\n  0\n}\n' > "$TMP_DIR/cap/main.pion"
set +e
CAPJ="$("$PIONC" check --json "$TMP_DIR/cap/main.pion")"
set -e
case "$CAPJ" in *E_EMBED_TOO_LARGE*) ;; *) fail "include_str limit after include_bytes: $CAPJ" ;; esac
ok "embed_build_info path errors ok"

# Windows device names and letter case: always an embed error or the real file,
# never a device read (which differ by host, so only the code family is fixed).
D="$TMP_DIR/devpkg"
printf 'ok' > "$D/sub/ok.txt"
printf 'let A : String = include_str("NUL")\nlet B : String = include_str("CON")\nlet C : String = include_str("sub/aux.txt")\nlet E : String = include_str("sub/con.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, A + B + C + E)\n  0\n}\n' > "$D/main.pion"
set +e
"$PIONC" check --json "$D/main.pion" > "$TMP_DIR/devpkg.json"
set -e
check devnames devpkg.json
printf 'let K : String = include_str("SUB/OK.TXT")\n\npub fn main(world : World) -> Int {\n  io_println(world, K)\n  0\n}\n' > "$D/case.pion"
if [ -f "$D/SUB/OK.TXT" ]; then
  "$PIONC" run "$D/case.pion" > "$TMP_DIR/case.out" || :
  text_of "$TMP_DIR/case.out"
  [ "$OUT" = "ok" ] || fail "case-insensitive file system: other letter case"
else
  set +e
  CJ2="$("$PIONC" check --json "$D/case.pion")"
  set -e
  case "$CJ2" in *E_EMBED_NOT_FOUND*) ;; *) fail "case-sensitive file system: $CJ2" ;; esac
fi
# CRLF text is embedded byte for byte.
printf 'a\r\nb\r\n' > "$D/crlf.txt"
printf 'let S : String = include_str("crlf.txt")\n\npub fn main(world : World) -> Int {\n  let mut cr = 0\n  let mut i = 0\n  while i < S.length() {\n    if S.code_unit_at(i) == 13 {\n      cr = cr + 1\n    }\n    i = i + 1\n  }\n  io_println(world, S.length().to_string() + " " + cr.to_string())\n  0\n}\n' > "$D/crlf.pion"
"$PIONC" run "$D/crlf.pion" > "$TMP_DIR/crlf.out" || :
text_of "$TMP_DIR/crlf.out"
[ "$OUT" = "6 2" ] || fail "CRLF not kept"
# A FIFO is refused without blocking on it.
if [ "$FIFO_OK" = "1" ]; then
  mkfifo "$D/fifo"
  printf 'let F : String = include_str("fifo")\n\npub fn main(world : World) -> Int {\n  io_println(world, F)\n  0\n}\n' > "$D/fifo.pion"
  set +e
  FFJ="$("$PIONC" check --json "$D/fifo.pion")"
  set -e
  case "$FFJ" in *E_EMBED_NOT_FILE*) ;; *) fail "FIFO: $FFJ" ;; esac
else
  echo "SKIP: embed_build_info FIFO (no mkfifo)"
fi
ok "embed_build_info device names, letter case, CRLF ok"

# `-D` errors: build, run and test parse and report them alike (one JSON object
# under --json).
W1="$TMP_DIR/dpkg"
printf '[package]\nname = "dpkg"\nversion = "1.0.0"\n' > "$W1/pion.toml"
printf 'let SHA : Option[String] = build_define("GIT_SHA")\n\npub fn main(world : World) -> Int {\n  io_println(world, SHA.unwrap_or("none"))\n  0\n}\n' > "$W1/src/main.pion"
for BAD in "-D" "-D NOEQ" "-D 1X=v" "-D A=1 -D A=2"; do
  set +e
  # shellcheck disable=SC2086
  MSG="$("$PIONC" build $BAD -o "$TMP_DIR/never" "$W1" 2>&1)"
  RC=$?
  set -e
  [ "$RC" -ne 0 ] || fail "\`$BAD\` accepted"
  case "$MSG" in
    *E_INVALID_ARGS*KEY=VALUE* | *E_INVALID_ARGS*"must match"* | *E_INVALID_ARGS*"pass it once"* | *E_INVALID_ARGS*"=VALUE"*) ;;
    *) fail "\`$BAD\`: $MSG" ;;
  esac
done
for CMD in build run test; do
  set +e
  "$PIONC" "$CMD" --json -D BAD "$W1" > "$TMP_DIR/dbad_$CMD.json" 2>&1
  set -e
  check dbad "dbad_$CMD.json" "$CMD --json -D BAD"
done
"$PIONC" build -D A=1 -D A=1 -DB=x=y -o "$TMP_DIR/dup_ok" "$W1" >/dev/null || fail "repeated identical -D rejected"
ok "embed_build_info -D errors ok"

# --- 5. CAS ----------------------------------------------------------------------------
# (checks.py fixtures wrote app/src/big.bin: 5000 random bytes.)
C5="$TMP_DIR/cas5"
printf 'lib-banner' > "$C5/lib/src/banner.txt"
printf '[package]\nname = "app"\nversion = "1.4.2"\n\n[dependencies]\nlib = { path = "../lib" }\n' > "$C5/app/pion.toml"
printf '[package]\nname = "lib"\nversion = "0.3.0"\n' > "$C5/lib/pion.toml"
printf 'let BANNER : String = include_str("banner.txt")\nlet LV : String = pkg_version()\n\npub fn banner() -> String {\n  BANNER + "@" + LV\n}\n\npub fn small() -> Int {\n  1\n}\n' > "$C5/lib/src/lib.pion"
printf 'import "lib"\n\nlet BIG : ImmBytes = include_bytes("big.bin")\nlet V : String = pkg_version()\nlet SHA : Option[String] = build_define("GIT_SHA")\n\npub fn main(world : World) -> Int {\n  io_println(world, BIG[1000].to_int().to_string())\n  io_println(world, "app " + V + " / " + lib::banner())\n  io_println(world, "sha=" + SHA.unwrap_or("none"))\n  0\n}\n' > "$C5/app/src/main.pion"
NB=0
build_diag() { # <want hit/miss> <label> <out> <extra args...>: the build's stdout + "hit/miss" must be WANT
  want="$1" label="$2" out="$3"
  shift 3
  NB=$((NB + 1))
  "$PIONC" build "$@" --diag-compile="$TMP_DIR/d$NB.json" -o "$out" "$C5/app" > "$TMP_DIR/d$NB.out"
  check cas "d$NB.out" "d$NB.json" "$want" "$label"
}
build_diag 0/2 "cold build" "$TMP_DIR/c0" -D GIT_SHA=abc123
build_diag 2/0 "unchanged rebuild" "$TMP_DIR/c0" -D GIT_SHA=abc123
build_diag 2/0 "-D order + unused key" "$TMP_DIR/c1" -D Z_UNUSED=1 -D GIT_SHA=abc123
build_diag 1/1 "new -D value" "$TMP_DIR/c2" -D GIT_SHA=def456
"$TMP_DIR/c2" > "$TMP_DIR/c2.out" || :
last_line "$TMP_DIR/c2.out"
[ "$OUT" = "sha=def456" ] || fail "new -D value not used"
first_line "$TMP_DIR/c2.out"
B0=$OUT
# byte 1000 of the embedded blob flipped (in place)
cp "$TMP_DIR/big.bin.flip" "$C5/app/src/big.bin"
build_diag 1/1 "edited embedded byte" "$TMP_DIR/c4" -D GIT_SHA=def456
"$TMP_DIR/c4" > "$TMP_DIR/c4.out" || :
first_line "$TMP_DIR/c4.out"
[ "$OUT" != "$B0" ] || fail "edited blob not re-embedded"
build_diag 2/0 "rebuild after edit" "$TMP_DIR/c5" -D GIT_SHA=def456
# The dependency's embedded file: lib misses, app hits (its signature is
# unchanged; the value is read through the lib's symbol).
printf 'lib-banner2' > "$C5/lib/src/banner.txt"
build_diag 1/1 "edited dependency file" "$TMP_DIR/c6" -D GIT_SHA=def456
"$TMP_DIR/c6" > "$TMP_DIR/c6.out" || :
prefixed_lines "$TMP_DIR/c6.out" "app "
[ "$OUT" = "app 1.4.2 / lib-banner2@0.3.0" ] || fail "dependency file not re-embedded"
# version = "1.4.2" -> "1.5.0", the rest of pion.toml as it was
printf '[package]\nname = "app"\nversion = "1.5.0"\n\n[dependencies]\nlib = { path = "../lib" }\n' > "$C5/app/pion.toml"
build_diag 1/1 "pion.toml version change" "$TMP_DIR/c7" -D GIT_SHA=def456
"$TMP_DIR/c7" > "$TMP_DIR/c7.out" || :
prefixed_lines "$TMP_DIR/c7.out" "app "
[ "$OUT" = "app 1.5.0 / lib-banner2@0.3.0" ] || fail "new version not used"
# A blob only an unused `let` holds (unused/large.bin) is dropped by the
# linker's section GC.
U="$TMP_DIR/unused"
printf 'let NEVER : ImmBytes = include_bytes("large.bin")\n\npub fn main(world : World) -> Int {\n  io_println(world, "u")\n  0\n}\n' > "$U/main.pion"
"$PIONC" build --release -o "$TMP_DIR/unused_bin" "$U/main.pion"
"$TMP_DIR/unused_bin" > "$TMP_DIR/unused.out" || :
text_of "$TMP_DIR/unused.out"
[ "$OUT" = "u" ] || fail "unused blob program"
check unused unused_bin

# --- 6. script mode ----------------------------------------------------------------------
S="$TMP_DIR/scripts"
printf 'from-cwd' > "$S/msg.txt"
printf 'from-script-dir' > "$S/d/msg.txt"
printf '#!/usr/bin/env pionc run\nlet M : String = include_str("msg.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, M)\n  0\n}\n' > "$S/d/script.pion"
cd "$S"
"$PIONC" run d/script.pion > "$TMP_DIR/script.out" || :
cd "$TMP_DIR"
text_of "$TMP_DIR/script.out"
[ "$OUT" = "from-script-dir" ] || fail "script base: '$OUT'"
# `run -e` code is the body of `main`: no top-level `let`, so a builtin there
# is `E_EMBED_CONTEXT`.
cd "$S"
"$PIONC" run -e 'io_println(world, include_str("msg.txt"))' > "$TMP_DIR/run_e.out" 2>&1 || :
cd "$TMP_DIR"
text_of "$TMP_DIR/run_e.out"
case "$OUT" in *E_EMBED_CONTEXT*) ;; *) fail "run -e expression: $OUT" ;; esac
ok "embed_build_info script mode ok"

# --- 7. check --server across requests: files change between requests --------------------
# (the requests run in checks.py verify, at this row)
Q="$TMP_DIR/srv2"
printf '[package]\nname = "srv2"\nversion = "1.0.0"\n' > "$Q/pion.toml"
printf '\377\376' > "$Q/src/data.txt"
printf 'A' > "$Q/src/a.txt"
printf 'B' > "$Q/src/b.txt"
printf 'let D : String = include_str("data.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, D)\n  0\n}\n' > "$Q/src/main.pion"
printf 'let TA : String = include_str("a.txt")\n\ntest "t" {\n  debug_assert(TA == "A", "a")\n}\n' > "$Q/src/foo_test.pion"
check server
ok "embed_build_info check --server across requests ok"

# --- 8. builtin names: a user definition shadows the builtin --------------------------------
SH="$TMP_DIR/shadow"
cat > "$SH/main.pion" <<'EOF'
fn include_str(p : String) -> String {
  "user:" + p
}

fn pkg_version() -> String {
  "user-ver"
}

pub fn main(world : World) -> Int {
  let include_bytes = fn(p : String) -> Int { p.length() }
  let build_define = fn(k : String) -> String { "d:" + k }
  io_println(world, include_str("missing.txt") + " " + pkg_version() + " " + include_bytes("nope.bin").to_string() + " " + build_define("X"))
  0
}
EOF
PION_CACHE_DIR="$TMP_DIR/shadow_cas" "$PIONC" run "$SH/main.pion" > "$TMP_DIR/shadow.out" || :
text_of "$TMP_DIR/shadow.out"
SHOUT=$OUT
[ "$SHOUT" = "user:missing.txt user-ver 8 d:X" ] || fail "user definitions of builtin names: $SHOUT"
check noemb shadow_cas
if [ "$HAVE_NODE" = 1 ]; then
  PION_CACHE_DIR="$TMP_DIR/shadow_cas" "$PIONC" build --target wasm32 -o "$TMP_DIR/shadow.wasm" "$SH/main.pion"
  node "$ROOT_DIR/runtime/pion_wasm_rt.mjs" "$TMP_DIR/shadow.wasm" > "$TMP_DIR/shadow_wasm.out" || :
  text_of "$TMP_DIR/shadow_wasm.out"
  [ "$OUT" = "$SHOUT" ] || fail "user definitions of builtin names (wasm32)"
fi
# A bare builtin name is no value; user names like the compiler's blob names
# are ordinary names (forgeblob/big.bin: 5500 bytes, its SHA-256 in forgeblob.sha).
printf 'pub fn main(world : World) -> Int {\n  let _ = include_str\n  0\n}\n' > "$SH/bare.pion"
set +e
BJ="$("$PIONC" check --json "$SH/bare.pion")"
set -e
case "$BJ" in *E_TYPE_MISMATCH*) ;; *) fail "bare builtin name: $BJ" ;; esac
read -r SHA < "$TMP_DIR/forgeblob.sha"
printf 'let __pion_embedb_%s_9999999 : ImmBytes = ImmBytes::from_string("")\nlet pion_embed_%s : Int = 3\nlet REAL : ImmBytes = include_bytes("big.bin")\n\npub fn main(world : World) -> Int {\n  let fake = __pion_embedb_%s_9999999\n  io_println(world, REAL.length().to_string() + " " + fake.length().to_string() + " " + pion_embed_%s.to_string())\n  0\n}\n' "$SHA" "$SHA" "$SHA" "$SHA" > "$TMP_DIR/forgeblob/main.pion"
"$PIONC" run "$TMP_DIR/forgeblob/main.pion" > "$TMP_DIR/forgeblob.out" || :
text_of "$TMP_DIR/forgeblob.out"
[ "$OUT" = "5500 0 3" ] || fail "user names like the compiler's blob names"
ok "embed_build_info builtin names ok"

# --- 9. review probes of #584: the text never carries a resolution ---------------------------
R7="$TMP_DIR/p0"
printf 'ok-text' > "$R7/b.txt"
cat > "$R7/forge.pion" <<'EOF'
let A : String = include_str ("a.txt")

pub fn main(world : World) -> Int {
  io_println(world, A)
  0
}
//@pion-embed-v1 evil
//@pion-embed include_str 612e747874 ok 6861636b6564
EOF
set +e
FJ="$("$PIONC" check --json "$R7/forge.pion")"
set -e
case "$FJ" in *E_EMBED_NOT_FOUND*) ;; *) fail "forged resolution comment: $FJ" ;; esac
# (b.txt and pipe.pion: the same bytes in s1 and s2)
printf 'ok-text' > "$R7/s1/b.txt"
printf 'ok-text' > "$R7/s2/b.txt"
for _d in s1 s2; do
  printf 'let P : String = "b.txt" |> include_str\nlet Q : String = include_str ("b.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, P)\n  io_println(world, Q)\n  0\n}\n' > "$R7/$_d/pipe.pion"
done
printf '// include_str(\n//@pion-embed-v1 0000\n//@pion-embed include_str 622e747874 ok 6861636b6564\n' >> "$R7/s2/pipe.pion"
"$PIONC" build --emit-ssa "$R7/o1/pipe.ssa" -o "$R7/o1/pipe" "$R7/s1/pipe.pion"
"$PIONC" build --emit-ssa "$R7/o2/pipe.ssa" -o "$R7/o2/pipe" "$R7/s2/pipe.pion"
"$R7/o1/pipe" > "$TMP_DIR/pipe1.out" || :
text_of "$TMP_DIR/pipe1.out"
[ "$OUT" = "ok-text
ok-text" ] || fail "pipe / spaced call forms"
"$R7/o2/pipe" > "$TMP_DIR/pipe2.out" || :
text_of "$TMP_DIR/pipe2.out"
[ "$OUT" = "ok-text
ok-text" ] || fail "pipe / spaced call forms with forged comments"
check same p0/o1/pipe.ssa p0/o2/pipe.ssa "trailing comments naming builtins changed the program"
printf 'let B : String = include_str("b.txt")\n\npub fn main(world : World) -> Int {\n  let unused = 1\n  io_println(world, B)\n  0\n}\n' > "$R7/lintme.pion"
LJ="$("$PIONC" lint --fix --json "$R7/lintme.pion")"
case "$LJ" in *'"ok":true'*) ;; *) fail "lint --fix manifest-less: $LJ" ;; esac
check nogrep p0/lintme.pion "let unused" "lint --fix did not fix the manifest-less source"
printf '[package]\nname = "lp"\nversion = "0.1.0"\n' > "$R7/lp/pion.toml"
printf 'pub fn main(world : World) -> Int {\n//@pion-embed-v1 tag\n  let unused = 1\n  io_println(world, "x")\n  0\n}\n' > "$R7/lp/src/main.pion"
cd "$R7/lp"
LJ2="$("$PIONC" lint --fix --json)"
cd "$TMP_DIR"
case "$LJ2" in *'"ok":true'*) ;; *) fail "lint --fix with a digest-like line: $LJ2" ;; esac
check nogrep p0/lp/src/main.pion "let unused" "lint --fix stopped at a digest-like line"
check line p0/lp/src/main.pion "//@pion-embed-v1 tag" "lint --fix dropped user text"
# A file named like an interface file is refused as input by every command.
P3="$TMP_DIR/p3"
printf 'stub-ok' > "$P3/t.txt"
for _f in main.pion renamed.pionstub; do
  printf 'let T : String = include_str("t.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, T)\n  0\n}\n' > "$P3/$_f"
done
"$PIONC" run "$P3/main.pion" > "$TMP_DIR/p3.out" || :
text_of "$TMP_DIR/p3.out"
[ "$OUT" = "stub-ok" ] || fail ".pion source"
"$PIONC" run "$P3/renamed.pionstub" > "$TMP_DIR/p3stub.out" 2>&1 || :
text_of "$TMP_DIR/p3stub.out"
case "$OUT" in *E_INTERNAL_ARTIFACT_INPUT*) ;; *) fail ".pionstub input: $OUT" ;; esac
ok "embed_build_info review probes ok"

# --- 10. the request record, determinism, deletion ----------------------------------------
XP="$TMP_DIR/xpkg"
printf '[package]\nname = "xlib"\nversion = "2.0.0"\n' > "$XP/lib/pion.toml"
printf '[package]\nname = "xapp"\nversion = "1.0.0"\n\n[dependencies]\nxlib = { path = "../lib" }\n' > "$XP/app/pion.toml"
printf 'one' > "$XP/lib/src/word.txt"
printf 'let W : String = include_str("word.txt")\n\npub fn word() -> String {\n  W\n}\n' > "$XP/lib/src/lib.pion"
printf 'import "xlib"\n\npub fn main(world : World) -> Int {\n  io_println(world, xlib::word())\n  0\n}\n' > "$XP/app/src/main.pion"
"$PIONC" build -o "$TMP_DIR/x1" "$XP/app"
"$TMP_DIR/x1" > "$TMP_DIR/x1.out" || :
text_of "$TMP_DIR/x1.out"
[ "$OUT" = "one" ] || fail "request record fixture"
# Truncated, altered or of another version: a plain miss that is rebuilt
# (each mode on every record of the cache, then a build and run).
python3 -SE "$CHECKS_PY" damage "$PY_TMP" "$PY_PIONC" || fail "damaged request records"
printf 'three' > "$XP/lib/src/word.txt"
set +e
IJ="$(PION_TEST_EMBED_REQS_MISMATCH=1 "$PIONC" build -o "$TMP_DIR/xi" "$XP/app" 2>&1)"
IRC=$?
set -e
[ "$IRC" -ne 0 ] || fail "injected request mismatch accepted"
case "$IJ" in *E_EMBED_INTERNAL*) ;; *) fail "injected request mismatch: $IJ" ;; esac
ok "embed_build_info request records ok"
for J in 1 8; do
  PION_CACHE_DIR="$TMP_DIR/cas_j$J" "$PIONC" build --jobs "$J" -D GIT_SHA=abc123 --emit-ssa "$TMP_DIR/j$J.ssa" -o "$TMP_DIR/j$J" "$C5/app"
done
"$PIONC" build --jobs 8 -D GIT_SHA=abc123 --emit-ssa "$TMP_DIR/jw.ssa" -o "$TMP_DIR/jw" "$C5/app"
check same j1.ssa j8.ssa "--jobs 1 and --jobs 8 SSA differ"
check same j1.ssa jw.ssa "cold and warm SSA differ"
"$PIONC" check "$XP/app" > /dev/null || fail "check before deletion"
rm "$XP/lib/src/word.txt"
set +e
DB="$("$PIONC" build -o "$TMP_DIR/xdel" "$XP/app" 2>&1)"
DBRC=$?
DC="$("$PIONC" check --json "$XP/app" 2>&1)"
DCRC=$?
set -e
[ "$DBRC" -ne 0 ] && [ "$DCRC" -ne 0 ] || fail "deleted embedded file: build rc $DBRC, check rc $DCRC"
case "$DB" in *E_EMBED_NOT_FOUND*) ;; *) fail "build after deletion: $DB" ;; esac
case "$DC" in *E_EMBED_NOT_FOUND*) ;; *) fail "check after deletion: $DC" ;; esac
ok "embed_build_info determinism and deletion ok"

# --- 11. e) the file is checked as the object opened ------------------------------------------
# A symbolic link (pointing out of the package) or a FIFO renamed over the
# checked file between the path checks and the open (test hook) is refused.
if [ "$SYMLINKS" = 1 ]; then
  R14="$TMP_DIR/race"
  printf '[package]\nname = "race"\nversion = "1.0.0"\n' > "$R14/pkg/pion.toml"
  printf 'secret' > "$R14/outside.txt"
  printf 'let I : String = include_str("in.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, I)\n  0\n}\n' > "$R14/pkg/src/main.pion"
  # (the test hook reads both paths natively: Windows paths under MSYS)
  if [ "$PY_TMP" != "$TMP_DIR" ]; then
    RSRC="$PY_TMP\\race\\pkg\\src"
  else
    RSRC="$(cd "$R14/pkg/src" && pwd -P)"
  fi
  printf 'inside' > "$RSRC/in.txt"
  ln -s "$R14/outside.txt" "$RSRC/evil"
  set +e
  RJ="$(PION_TEST_EMBED_SWAP="$RSRC/evil=>$RSRC/in.txt" "$PIONC" check --json "$R14/pkg" 2>&1)"
  set -e
  case "$RJ" in *E_EMBED_ESCAPE*) ;; *) fail "symbolic link swapped in after the checks: $RJ" ;; esac
  rm -f "$RSRC/in.txt"
  printf 'inside' > "$RSRC/in.txt"
  "$PIONC" run "$R14/pkg" > "$TMP_DIR/race.out" || :
  text_of "$TMP_DIR/race.out"
  [ "$OUT" = "inside" ] || fail "race fixture"
  echo "embed_build_info opened-object checks (symbolic link) ok"
else
  echo "SKIP: embed_build_info opened-object checks, symbolic link (no symlinks)"
fi
if [ "$FIFO_OK" = 1 ]; then
  R15="$TMP_DIR/race2"
  printf '[package]\nname = "race2"\nversion = "1.0.0"\n' > "$R15/pkg/pion.toml"
  printf 'let I : String = include_str("in.txt")\n\npub fn main(world : World) -> Int {\n  io_println(world, I)\n  0\n}\n' > "$R15/pkg/src/main.pion"
  if [ "$PY_TMP" != "$TMP_DIR" ]; then
    RSRC2="$PY_TMP\\race2\\pkg\\src"
  else
    RSRC2="$(cd "$R15/pkg/src" && pwd -P)"
  fi
  printf 'inside' > "$RSRC2/in.txt"
  mkfifo "$RSRC2/fifo"
  set +e
  RJ="$(PION_TEST_EMBED_SWAP="$RSRC2/fifo=>$RSRC2/in.txt" "$PIONC" check --json "$R15/pkg" 2>&1)"
  set -e
  case "$RJ" in *E_EMBED_NOT_FILE*) ;; *) fail "FIFO swapped in after the checks: $RJ" ;; esac
  echo "embed_build_info opened-object checks (FIFO) ok"
else
  echo "SKIP: embed_build_info opened-object checks, FIFO (no mkfifo)"
fi

# --- 4.-10.: the queued checks (7. included), then the ok lines -----------------------------
python3 -SE "$CHECKS_PY" verify "$PY_TMP" "$PY_PIONC" checks.tsv || fail "queued checks of 4.-10."

# --- 1.-3. and 11. a)-d): join the tables --------------------------------------------------
if wait "$PY_PID"; then
  cat "$TMP_DIR/tables.log"
else
  cat "$TMP_DIR/tables.log" >&2
  PY_PID=""
  fail "tables"
fi
PY_PID=""
[ "$HAVE_NODE" = 1 ] || echo "SKIP: embed_build_info Wasm32 rows (node not found)"
echo "embed_build_info: all ok"
