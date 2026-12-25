#!/bin/sh
# Generic declarations of clean files in a selective (warm) unit build.
# A warm rebuild after editing only the caller type-checks the dirty units and,
# of every clean file, only its generic declarations (`check_package_selective`):
# the clean files' generic bodies are monomorphized in the dirty unit, so their
# trait-bound method calls, `==` on type parameters and inherent generic methods
# must be resolved there (`pair_max: unsupported builtin method Int::score`
# without them). Cold `--jobs 4` build, then:
#   1. edit the caller only: the warm rebuild takes the selective path
#      (`tcset HIT`, no full check), runs right, and its binary equals a fresh
#      `--jobs 1` build of the same sources;
#   2. edit non-generic code of a file whose generic chain calls into another
#      clean file (generic bodies unchanged, so still selective): the same;
#   3. edit the caller to instantiate the generics at a new type: the same.
set -eu
PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
import hashlib
import os
import platform
import subprocess
import sys

PIONC = os.path.abspath(sys.argv[1])
TMP = sys.argv[2]
NAME = "selective_generic_warm"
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
    # Enough source (>= 16 KiB in all) for `--jobs 4` to fork the Pass 3 pool.
    return "".join(
        f"pub fn {tag}_fill_{i}(x : Int) -> Int {{\n  let mut s = x\n  s = s * {i % 7 + 2} + {i}\n  s\n}}\n\n"
        for i in range(n))


MAIN = """pub fn main(w : World) -> Int {
  let p = pair_max(3, 9)
  let b = Box::{ v: 4 }
  let q = Pair::{ x: 1, y: 2 } == Pair::{ x: 1, y: 2 }
  let n = count_eq([1, 2, 1, 1], 1)
  let t = top_score([5, 8, 2]) + c_bonus()
  let s = sum_scores([1, 2, 3])
  note_best(p, b.v)
  io_println(w, BANNER.trim() + " " + p.to_string() + " " + b.best(7).to_string() + " " + q.to_string() + " " + n.to_string() + " " + t.to_string() + " " + s.to_string() + " " + LOG.length().to_string() + " " + LOG[0])
  0
}
"""

FILES = {
    "a.pion": MAIN + filler("a", 60),
    "b.pion": """let BANNER : String = include_str("banner.txt")
pub let LOG : Array[String] = []

pub trait Score {
  fn score(self : Self) -> Int
  fn zero() -> Self
}

impl Score for Int {
  fn score(self : Int) -> Int {
    self
  }

  fn zero() -> Int {
    0
  }
}

impl Score for String {
  fn score(self : String) -> Int {
    self.length()
  }

  fn zero() -> String {
    ""
  }
}

pub fn pair_max[T : Score](a : T, b : T) -> T {
  if a.score() > b.score() { a } else { b }
}

pub struct Box[T] {
  v : T
}

pub fn Box::best[T : Score](self : Box[T], o : T) -> Int {
  pair_max(self.v, o).score() + T::zero().score()
}

pub struct Pair[T] {
  x : T
  y : T
}

impl[T : Eq] Eq for Pair[T] {
  fn equal(self : Pair[T], other : Pair[T]) -> Bool {
    self.x == other.x && self.y == other.y
  }
}

pub fn count_eq[T : Eq](xs : Array[T], x : T) -> Int {
  let mut n = 0
  for y in xs {
    if y == x {
      n = n + 1
    }
  }
  n
}

pub fn note_best[T : Score](a : T, b : T) -> Unit {
  LOG.push("best=" + pair_max(a, b).score().to_string() + "/" + helper_scale().to_string())
}
""" + filler("b", 60),
    "c.pion": """pub fn top_score[T : Score](xs : Array[T]) -> Int {
  let mut best = T::zero()
  for x in xs {
    best = pair_max(best, x)
  }
  best.score() * SCALE
}

pub fn sum_scores[T : Score](xs : Array[T]) -> Int {
  let mut s = 0
  for x in xs {
    s = s + x.score()
  }
  s
}

pub fn c_bonus() -> Int {
  0
}
""" + filler("c", 60),
    "d.pion": """pub let SCALE : Int = 10

fn helper_scale() -> Int {
  SCALE + 1
}
""" + filler("d", 80),
    "banner.txt": "selective generics\n",
}

RUNS = [0]


def build(pkg, jobs, cas=None):
    RUNS[0] += 1
    cas = cas or os.path.join(TMP, f"cas_{RUNS[0]}")
    os.makedirs(cas, exist_ok=True)
    out = os.path.join(TMP, f"bin_{RUNS[0]}")
    env = dict(os.environ, PION_CACHE_DIR=cas, PION_CAS_TRACE="1")
    for k in ("PION_NO_PAR_PASS3", "PION_NO_FORK_EMIT", "PION_SIG_FORCE_FULL"):
        env.pop(k, None)
    p = subprocess.run([PIONC, "build", "--release", "--jobs", jobs, "-o", out, pkg],
                       capture_output=True, text=True, env=env)
    trace = [l for l in p.stderr.splitlines() if l.startswith("[cas]")]
    err = "\n".join(l for l in p.stderr.splitlines() if not l.startswith("[cas]"))
    return {"rc": p.returncode, "out": p.stdout, "err": err, "trace": trace, "bin": out}


def run(r):
    p = subprocess.run([r["bin"]], capture_output=True, text=True)
    if p.returncode != 0:
        fail(f"{r['bin']} exited {p.returncode}: {p.stdout}{p.stderr}")
    return p.stdout.strip()


def digest(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def traced(r, word):
    return any(word in l for l in r["trace"])


pkg = os.path.join(TMP, "sgw")
for name, text in FILES.items():
    write(os.path.join(pkg, name), text)
cas = os.path.join(TMP, "cas_warm")
cold = build(pkg, "4", cas=cas)
if cold["rc"] != 0:
    fail(f"cold build failed: {cold['out']}\n{cold['err']}")
want = "selective generics 9 7 true 3 80 6 1 best=9/11"
if run(cold) != want:
    fail(f"cold build output {run(cold)!r}, expected {want!r}")
print(f"[PASS] {NAME}: cold --jobs 4 build runs: {want}")

STEPS = (
    ("caller edited", "a.pion", lambda t: t.replace("pair_max(3, 9)", "pair_max(3, 19)", 1),
     "selective generics 19 7 true 3 80 6 1 best=19/11"),
    ("non-generic code of a generic file edited", "c.pion", lambda t: t.replace("pub fn c_bonus() -> Int {\n  0\n}", "pub fn c_bonus() -> Int {\n  1\n}", 1),
     "selective generics 19 7 true 3 81 6 1 best=19/11"),
    ("caller instantiates at a new type", "a.pion",
     lambda t: t.replace("let s = sum_scores([1, 2, 3])", "let s = sum_scores([1, 2, 3]) + sum_scores([\"ab\", \"cde\"]) + pair_max(\"x\", \"yz\").score() + Box::{ v: \"q\" }.best(\"rs\") + count_eq([\"u\", \"u\"], \"u\")", 1),
     "selective generics 19 7 true 3 81 17 1 best=19/11"),
)
for label, fname, edit, expect in STEPS:
    path = os.path.join(pkg, fname)
    with open(path, encoding="utf-8") as f:
        old = f.read()
    new = edit(old)
    if new == old:
        fail(f"{label}: the edit did not apply")
    write(path, new)
    warm = build(pkg, "4", cas=cas)
    if warm["rc"] != 0:
        fail(f"{label}: warm rebuild failed: {warm['out']}\n{warm['err']}")
    if DIRECT_OBJ:
        if not traced(warm, "tcset=sgw HIT"):
            fail(f"{label}: the warm rebuild did not take the selective path: {warm['trace']}")
        if traced(warm, "par_pass3 workers") or traced(warm, "tcset=sgw RECORD"):
            fail(f"{label}: the warm rebuild checked the whole package: {warm['trace']}")
    got = run(warm)
    if got != expect:
        fail(f"{label}: warm rebuild output {got!r}, expected {expect!r}")
    fresh = build(pkg, "1")
    if fresh["rc"] != 0:
        fail(f"{label}: fresh --jobs 1 build failed: {fresh['out']}\n{fresh['err']}")
    if run(fresh) != expect or digest(fresh["bin"]) != digest(warm["bin"]):
        fail(f"{label}: warm rebuild differs from a fresh --jobs 1 build")
    print(f"[PASS] {NAME}: {label}: selective warm rebuild runs {expect!r}, binary identical to a fresh --jobs 1 build")
PYEOF
