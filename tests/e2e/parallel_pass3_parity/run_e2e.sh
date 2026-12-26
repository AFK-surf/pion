#!/bin/sh
# Parallel Pass 3 of a full multi-file unit build (`drv_p3_pool_check`):
# forked workers check the bodies of their own files and then emit those same
# units. Against `--jobs 1` and `PION_NO_PAR_PASS3=1` on fresh caches:
#   1. a clean package (cross-file generics, written globals read elsewhere,
#      a constant chain across files, `include_str`, typed `#feff` facts):
#      same binary, same output, same unit SSA and object keys, and the pool
#      really checked and emitted;
#   2. type errors in several files (E_MISSING_TYPE quick-fix, E_TYPE_MISMATCH,
#      unbounded type parameter in `impl Eq`): byte-identical text and
#      `--json` diagnostics, no object published;
#   3. a global written in one file and read across `spawn` in another:
#      the same E_NOT_SEND, no object published;
#   4. a constant cycle across files: the same E_CONST_CYCLE;
#   5. one file edited after the parallel build: the incremental (selective)
#      rebuild is right and equals a fresh `--jobs 1` build.
set -eu
. "$(dirname -- "$0")/../lib.sh"
PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
python3 -S - "$PIONC" "$TMP_DIR" "$E2E_DIR" <<'PYEOF'
import hashlib
import os
import platform
import subprocess
import sys

sys.path.insert(0, sys.argv[3])
sys.dont_write_bytecode = True
import unit_recs

PIONC = os.path.abspath(sys.argv[1])
TMP = sys.argv[2]
NAME = "parallel_pass3_parity"
DIRECT_OBJ = (platform.system(), platform.machine().lower()) in (
    ("Darwin", "arm64"), ("Darwin", "aarch64"), ("Linux", "x86_64"), ("Linux", "amd64"))


def fail(msg):
    print(f"[FAIL] {NAME}: {msg}")
    sys.exit(1)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def filler(tag, n):
    # Enough source (>= 16 KiB in all) for `--jobs 4` to fork the pool.
    return "".join(
        f"pub fn {tag}_fill_{i}(x : Int) -> Int {{\n  let mut s = x\n  s = s * {i % 7 + 2} + {i}\n  s\n}}\n\n"
        for i in range(n))


CLEAN = {
    "a.pion": """let HELP : String = include_str("help.txt")
pub let BASE : Int = 40
pub let LOG : Array[String] = []

pub fn main(w : World) -> Int {
  note("start")
  let p = pair_max(3, 9)
  let total = STEP + p + seen() + sum_all([1, 2, 3])
  io_println(w, HELP.trim() + " " + total.to_string() + " " + LOG.length().to_string())
  0
}
""" + filler("a", 60),
    "b.pion": """pub let STEP : Int = BASE + 2

pub trait Score {
  fn score(self : Self) -> Int
}

impl Score for Int {
  fn score(self : Int) -> Int {
    self
  }
}

pub fn pair_max[T : Score](a : T, b : T) -> T {
  if a.score() > b.score() { a } else { b }
}

pub fn note(s : String) -> Unit {
  LOG.push(s)
}
""" + filler("b", 60),
    "c.pion": """pub fn seen() -> Int {
  note("seen")
  LOG.length()
}

pub fn sum_all(xs : Array[Int]) -> Int {
  let mut s = 0
  for x in xs {
    s = s + x
  }
  s
}
""" + filler("c", 60),
    "d.pion": filler("d", 80),
    "help.txt": "parallel pass3\n",
}

ERRORS = {
    "a.pion": """pub fn main(w : World) -> Int {
  io_println(w, half(4).to_string())
  0
}

fn half(x : Int) -> Int {
  let s : String = x / 2
  0
}
""" + filler("a", 60),
    "b.pion": """pub fn wrong() -> String {
  42
}
""" + filler("b", 60),
    "c.pion": """struct Box[T] {
  v : T
}

impl[T] Eq for Box[T] {
  fn equal(self : Box[T], other : Box[T]) -> Bool {
    self.v == other.v
  }
}
""" + filler("c", 60),
    "d.pion": filler("d", 80),
}

MUT_GLOBAL = {
    "a.pion": """let CELLS : Array[Int] = []

pub fn main(w : World) -> Int {
  bump(1)
  scope(w, fn(s : Scope) -> Unit {
    spawn(s, fn() -> Unit {
      let _ = peek()
    })
  })
  0
}
""" + filler("a", 60),
    "b.pion": """pub fn bump(x : Int) -> Unit {
  CELLS.push(x)
}
""" + filler("b", 60),
    "c.pion": """pub fn peek() -> Int {
  CELLS.length()
}
""" + filler("c", 60),
    "d.pion": filler("d", 80),
}

CYCLE = {
    "a.pion": """pub let X : Int = Y + 1

pub fn main(w : World) -> Int {
  io_println(w, X.to_string())
  0
}
""" + filler("a", 60),
    "b.pion": "pub let Y : Int = X + 1\n" + filler("b", 60),
    "c.pion": filler("c", 60),
    "d.pion": filler("d", 80),
}

RUNS = [0]


def make_pkg(files, tag):
    d = os.path.join(TMP, tag)
    for name, text in files.items():
        write(os.path.join(d, name), text)
    return d


def trace_on(env):
    return env.get("PION_CAS_TRACE") == "1"


def build(pkg, mode, extra=(), cas=None, trace=True, out=None):
    RUNS[0] += 1
    cas = cas or os.path.join(TMP, f"cas_{RUNS[0]}_{mode}")
    os.makedirs(cas, exist_ok=True)
    out = out or os.path.join(TMP, f"bin_{RUNS[0]}_{mode}")
    env = dict(os.environ, PION_CACHE_DIR=cas, PION_KEEP_NATIVE_SSA="1")
    for k in ("PION_NO_PAR_PASS3", "PION_CAS_TRACE", "PION_NO_FORK_EMIT"):
        env.pop(k, None)
    if trace:
        env["PION_CAS_TRACE"] = "1"
    jobs = "4"
    if mode == "j1":
        jobs = "1"
    elif mode == "nopar":
        env["PION_NO_PAR_PASS3"] = "1"
    p = subprocess.run([PIONC, "build", "--release", "--jobs", jobs, *extra, "-o", out, pkg],
                       capture_output=True, env=env)
    p.stdout = p.stdout.decode("utf-8", "surrogateescape")
    p.stderr = p.stderr.decode("utf-8", "surrogateescape")
    trace = [l for l in p.stderr.splitlines() if l.startswith("[cas]")]
    # Untraced runs keep the raw bytes for exact diagnostics comparison.
    err = p.stderr if not trace_on(env) else "\n".join(l for l in p.stderr.splitlines() if not l.startswith("[cas]"))
    return {"rc": p.returncode, "out": p.stdout, "err": err, "trace": trace, "cas": cas, "bin": out}


def digest(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def peff_view(cas):
    return {n: body for n, body in sorted(unit_recs.read(cas).items()) if n.endswith(".peff")}


def cas_view(cas):
    ssa_dir = os.path.join(cas, "ssa")
    ssa = {n: digest(os.path.join(ssa_dir, n)) for n in sorted(os.listdir(ssa_dir)) if n.endswith(".ssa")} \
        if os.path.isdir(ssa_dir) else {}
    obj_dir = os.path.join(cas, "obj")
    objs = {n: digest(os.path.join(obj_dir, n)) for n in sorted(os.listdir(obj_dir)) if n.endswith(".o")} \
        if os.path.isdir(obj_dir) else {}
    return ssa, objs


def traced(r, word):
    return any(word in l for l in r["trace"])


# 1. Clean package: same bytes three ways, and the pool did the work.
pkg = make_pkg(CLEAN, "clean")
par, j1, nopar = build(pkg, "par"), build(pkg, "j1"), build(pkg, "nopar")
for r in (par, j1, nopar):
    if r["rc"] != 0:
        fail(f"clean build failed: {r['out']}\n{r['err']}")
if DIRECT_OBJ:
    if not traced(par, "par_pass3 workers=4") or not traced(par, "par_pass3 emit=workers"):
        fail(f"--jobs 4 did not check and emit in the pool: {par['trace']}")
    if traced(par, "parent_check"):
        fail(f"the build process re-checked the package: {par['trace']}")
for r in (j1, nopar):
    if traced(r, "par_pass3"):
        fail(f"pool used where it must not be: {r['trace']}")
want = subprocess.run([j1["bin"]], capture_output=True, text=True).stdout
if want.strip() != "parallel pass3 59 2":
    fail(f"unexpected program output {want!r}")
for r in (par, nopar):
    got = subprocess.run([r["bin"]], capture_output=True, text=True).stdout
    if got != want:
        fail(f"program output differs: {got!r} vs {want!r}")
    if digest(r["bin"]) != digest(j1["bin"]):
        fail("binary differs from --jobs 1")
v_par, v_j1, v_nopar = cas_view(par["cas"]), cas_view(j1["cas"]), cas_view(nopar["cas"])
if not v_par[0] or v_par[0] != v_j1[0] or v_par[0] != v_nopar[0]:
    fail("unit SSA (names or bytes) differ between the pool, --jobs 1 and PION_NO_PAR_PASS3=1")
if not v_par[1] or v_par[1] != v_nopar[1] or v_par[1] != v_j1[1]:
    fail("unit objects (keys or bytes) differ between the pool, --jobs 1 and PION_NO_PAR_PASS3=1")
p_par, p_j1, p_nopar = peff_view(par["cas"]), peff_view(j1["cas"]), peff_view(nopar["cas"])
if not p_par or p_par != p_j1 or p_par != p_nopar:
    fail(f"typed effect sidecars (.peff) differ: {len(p_par)} / {len(p_j1)} / {len(p_nopar)}")
print(f"[PASS] {NAME}: clean package: binary, {len(v_par[0])} unit SSA, {len(v_par[1])} objects and {len(p_par)} .peff identical (pool / --jobs 1 / serial)")

MISSING = dict(ERRORS)
MISSING["d.pion"] = "fn twice(x : Int) {\n  x * 2\n}\n" + filler("d", 80)

# 2-4. Diagnostics: byte-identical, nothing published. Each package's traced
# run shows where the parallel check stopped (the serial check then reports).
for tag, files, code, stop in (
        ("errors", ERRORS, "E_TYPE_MISMATCH", "fallback=barrier1"),
        ("missing_type", MISSING, "E_MISSING_TYPE", "fallback=pass12"),
        ("mut_global", MUT_GLOBAL, "E_NOT_SEND", "fallback="),
        ("cycle", CYCLE, "E_CONST_CYCLE", "fallback=const_plan")):
    pkg = make_pkg(files, tag)
    t = build(pkg, "par")
    if t["rc"] == 0 or (DIRECT_OBJ and not traced(t, stop)):
        fail(f"{tag}: expected the parallel check to stop with {stop}: {t['trace']}")
    if cas_view(t["cas"])[1]:
        fail(f"{tag}: objects published for a package that does not type-check")
    for extra in ((), ("--json",)):
        out = os.path.join(TMP, f"out_{tag}")
        a = build(pkg, "par", extra, trace=False, out=out)
        b = build(pkg, "j1", extra, trace=False, out=out)
        c = build(pkg, "nopar", extra, trace=False, out=out)
        for other, label in ((b, "--jobs 1"), (c, "PION_NO_PAR_PASS3=1")):
            if a["rc"] == 0 or (a["rc"], a["out"], a["err"]) != (other["rc"], other["out"], other["err"]):
                fail(f"{tag} {extra}: diagnostics differ\n--jobs 4 rc={a['rc']}\n{a['out']}{a['err']}\n{label} rc={other['rc']}\n{other['out']}{other['err']}")
        if extra and tag in ("errors", "missing_type") and '"edits"' not in a["out"] + a["err"]:
            fail(f"{tag}: expected machine edits in the --json diagnostics\n{a['out']}{a['err']}")
        if code not in a["out"] + a["err"]:
            fail(f"{tag}: expected {code} in\n{a['out']}{a['err']}")
        if tag == "errors" and "E_TRAIT_NOT_IMPLEMENTED" not in a["out"] + a["err"]:
            fail(f"errors: expected E_TRAIT_NOT_IMPLEMENTED in\n{a['out']}{a['err']}")
        for r in (a, b, c):
            if cas_view(r["cas"])[1] or peff_view(r["cas"]):
                fail(f"{tag}: objects or .peff published for a package that does not type-check")
    print(f"[PASS] {NAME}: {tag}: {code} text and --json diagnostics identical to --jobs 1 and the serial check ({stop.rstrip('=')}), 0 objects published")

# 5. Incremental: edit one file after the parallel build.
pkg = make_pkg(CLEAN, "incr")
cas = os.path.join(TMP, "cas_incr")
first = build(pkg, "par", cas=cas)
if first["rc"] != 0:
    fail(f"incremental base build failed: {first['err']}")
write(os.path.join(pkg, "c.pion"), CLEAN["c.pion"].replace("let mut s = 0\n", "let mut s = 100\n", 1))
again = build(pkg, "par", cas=cas)
fresh = build(pkg, "j1")
if again["rc"] != 0 or fresh["rc"] != 0:
    fail(f"incremental rebuild failed: {again['err']} {fresh['err']}")
if DIRECT_OBJ and traced(again, "par_pass3 workers"):
    fail(f"the incremental rebuild took the full path: {again['trace']}")
got = subprocess.run([again["bin"]], capture_output=True, text=True).stdout
if got.strip() != "parallel pass3 159 2" or digest(again["bin"]) != digest(fresh["bin"]):
    fail(f"incremental rebuild differs from a fresh --jobs 1 build: {got!r}")
print(f"[PASS] {NAME}: one-file edit after the parallel build rebuilds incrementally, identical to a fresh --jobs 1 build")
PYEOF
