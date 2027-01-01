"""Random edits, each judged by a build from an empty cache.

shadow.py <pionc> <empty dir> [<edits> [<seed>]]

A warm cache follows a chain of edits. After each one everything it holds for
the sources as they are now, whether made again or taken from an earlier build,
must be byte for byte what an empty cache gives: the program, the stubs and
signatures of every package, the objects of every unit and the records (but for
what `same_record` allows). So a
unit, stub or order that a build took for reusable is made anew each time and
compared. Two large packages, one on the other, and two small ones are built
side by side. An edit changes one to three bodies or values, sometimes in both
large packages, each chosen to move something that other files or packages
learn of a body: see `lib` and `mid`."""
import glob
import os
import random
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

PIONC, TMP = sys.argv[1:3]
EDITS = int(sys.argv[3]) if len(sys.argv) > 3 else 12
SEED = int(sys.argv[4]) if len(sys.argv) > 4 else int(os.environ.get("PION_SHADOW_SEED") or os.environ.get("PION_UNITS_SEED", "17"))
FILES = 20
JOBS = (8, 1, 4, 2)
WARM = os.path.join(TMP, "warm")

HEAD = """pub struct Big { pub a : Int, pub b : Int, pub c : Int, pub d : Int, pub name : String }
pub val struct Pair { pub x : Int, pub y : Int }
pub val struct Wide { pub p : Int64, pub q : Int64, pub r : Int64, pub s : Int64, pub t : Int }
pub trait Shown { fn shown(self : Self) -> String }
impl Shown for Big { fn shown(self : Big) -> String { self.name } }
pub fn big(n : Int) -> Big { Big::{ a: n, b: n + 1, c: n, d: 2, name: "b" + n.to_string() } }
pub fn wide(n : Int) -> Wide { Wide::{ p: 1L, q: 2L, r: 3L, s: 4L, t: n } }
fn Big::sum(self : Big) -> Int { let mut s = 0; for i in 0..<self.d { s = s + self.b * i }; s }
"""

# One file: `{i}` is its number, `{j}`, `{k}`, `{l}` are others, `{L}` the package
# below or nothing. Each `<name>` is replaced by one of its forms.
FILE = """let K{i} : Int = <const>
let T{i} : Array[Int] = made{i}(2)
fn made{i}(n : Int) -> Array[Int] { let mut i = n; while i > 9 { i = i / 2 }; <made> }
fn low{i}(n : Int) -> Int { <low> }
fn loops{i}(n : Int) -> Int { let mut i = n; while i > 9 { i = i / 3 }; <loops> }
fn takes{i}(xs : Array[Int], n : Int) -> Int { let mut i = n; while i > 9 { i = i / 3 }; <takes> }
fn calls{i}(n : Int, f : (Int) -> Int) -> Int { let mut i = n; while i > 9 { i = i / 3 }; <calls> }
fn text{i}(n : Int) -> String { if n > {i} { "a{i}" } else { <text> } }
fn pair{i}(n : Int) -> Pair { <pair> }
fn views{i}(b : Big, n : Int) -> Int { let mut i = n; while i > 9 { i = i / 3 }; <views> }
fn sets{i}(n : Int) -> Int { let mut i = n; while i > 9 { i = i / 3 }; <sets> }
fn gen{i}[T](x : T, n : Int) -> Array[T] { let mut i = n; while i > 9 { i = i / 3 }; <gen> }
struct Own{i} { b : Big, n : Int }
impl Shown for Own{i} { fn shown(self : Own{i}) -> String { <shown> } }
fn cross{i}(b : Big) -> Int { let mut s = b.a; <cross> }
fn Big::m{i}(self : Big) -> Int { <method> }
fn copy{i}(v : Wide, n : Int) -> Wide { let mut i = n; while i > 9 { i = i / 3 }; <copy> }
fn some{i}(v : Wide, n : Int) -> Option[Wide] { let mut i = n; while i > 9 { i = i / 3 }; <some> }
#no_io
fn proved{i}(n : Int) -> Int { <proved> }
#no_io
fn both{i}(mut a : Array[Int], b : Array[Int]) -> Unit { a.push(b[0]) }
fn reads{i}(xs : Array[Int]) -> Int { <reads> }
pub fn fresh{i}(n : Int) -> Array[Int] { <fresh> }
fn pick{i}(xs : Array[Array[Int]]) -> Array[Int] { <pick> }
fn apart{i}(n : Int) -> Int { let mut a = [n]; let b = [n + 1]; let s = reads{j}(a); both{k}(mut a, b); s + a.length() }
pub fn sink{i}(b : Big, out : Array[Big]) -> Int { let c = big(1); <sink> }
pub fn[T : Eq] same{i}(a : T, b : T) -> Int { if a == b { <same> } else { 2 } }
pub fn small{i}(n : Int) -> Int { <small> }
pub fn user{i}(n : Int) -> Int {
  let xs = [n, low{j}(n)]
  let out : Array[Big] = []
  let b = big(n)
  let p = pair{k}(n)
  let mut s = K{j} + T{k}[1] + calls{j}(n, fn(q) { q + n }) + gen{l}(n, 2).length() + p.x + p.y
  for q in 0..<xs.length() { s = s + xs[q] + takes{k}(xs, 0) }
  s + text{j}(n).length() + views{l}(b, n) + sets{j}(n) + b.m{k}() + sink{l}(big(n), out) + out.length() + same{j}(n, 3) + gen{j}("s", n).length() +
    Own{k}::{ b, n }.shown().length() + cross{l}(b) +
    copy{j}(wide(n), n).t + (match some{k}(wide(n), n) { Some(v) => v.t; None => 0 }) + proved{l}(n % 9) + apart{k}(n) + fresh{l}(n).length()
}
"""
FORMS = {
    "const": ["{i}", "{i} + 1", "low{j}({i})", "loops{k}(3)"],
    "made": ["[i, {i}]", "[i, {i}, 1]", "[low{j}(i), 2]"],
    "low": ["n * 2", "n * 3 + {i}", "n + {k}", "if n > 4 { n } else { 0 }"],
    "loops": ["i", "i + low{j}(n)", "i + T{j}.length()"],
    "takes": ["i + xs.length()", "xs.push(i); i", "if i > 3 { xs[0] = i }; i", "i + takes_more{i}(xs)"],
    "calls": ["i + f(i)", "let fs = [f]; i + fs[0](i)", "i + low{k}(f(i))"],
    "text": ['"b"', "n.to_string()", 'if n == 3 { "c" } else { "d" }'],
    "pair": ["Pair::{ x: n, y: {i} }", "if n > 3 { Pair::{ x: 1, y: n } } else { pair_of{i}(n) }", "pair_of{i}(n)"],
    "views": ["i + b.a", "KEPT.push(b); i", "i + b.sum()", "i + b.m{j}()", "i + b.shown().length()"],
    "sets": ["i", "T{j}[0] = n; i", "T{i}.push(n); i", "i + T{k}[0]"],
    "gen": ["[x, x]", "[x]", 'if i > 90 { panic("no") }; [x, x]', "ignore(low{j}(i)); [x]"],
    "method": ["self.a", "self.b + low{j}(self.a)", "KEPT.push(self); 1", "self.sum()"],
    "sink": ["out.push(c); b.sum() + c.a", "out.push(b); b.sum() + c.a", "out.push(c); b.m{j}() + c.a", "views{j}(b, 1) + c.a", "b.sum() + c.a"],
    "shown": ["self.b.name", "KEPT.push(self.b); text{j}(self.n)", "self.b.sum().to_string()", 'if low{j}(self.n) > 3 { "x" } else { "y" }'],
    # On either side of the length up to which a body is lowered for the analyses.
    "cross": ["s = s * 3 + 1; " * n + end for n in (14, 15, 16) for end in ("s + b.sum()", "KEPT.push(b); s")],
    "same": ["1", "low{j}(1)", "loops{k}(1)", "hidden{i}(1)"],
    # A wide value comes back by a copy of the parameter itself, or by another way.
    "copy": ["v", "Wide::{ ..v, t: i }", "copy_more{j}(v)", "WIDE.push(v); v", "if i > 3 { v } else { wide(i) }"],
    "some": ["Some(v)", "Some(copy_more{j}(v))", "if i > 3 { None } else { Some(v) }", "WIDE.push(v); Some(v)", "let c = copy_more{j}(v); if c.t > 3 { Some(wide(i)) } else { None }"],
    "proved": ["n * 2", "n * 3 + {i}", "proved_more{j}(n)", "let mut s = 0; for q in 0..<4 { s = s + q * n }; s"],
    # What the check of `apart` asks about, and what the stub does: neither tells of the other.
    "reads": ["xs.length()", "xs.length() + 1", "low{k}(xs[0])", "reads_more{l}(xs)"],
    "fresh": ["if n > 3 { turn{i}(n - 4) } else { [n] }", "[n, {i}]", "T{j}", "let s = reads{k}([n]); made{l}(s)", "if n > 3 { fresh{j}(n - 4) } else { [n] }", "fresh_more{k}(n)"],
    # Whether a part of what a lock guards goes on to the function that takes it.
    "pick": ["xs[0]", "[xs[0][0]]", "pick_more{j}(xs)", "unsafe { xs[0] }", "let s = reads{k}(xs[0]); [s]"],
    "locks": ["low{j}(n)", "proved{k}(n % 9)", "n + {i}", "let xs = [n, low{j}(n)]; xs[1]"],
    "holds": ["let _ = total.update(fn(t) { t + got })", "let t = total.lock(); total.unlock(t + got)", "let _ = total.update(fn(t) { t + low{k}(got) })"],
    "long": ["v9 + b.m{j}()", "KEPT.push(b); v9", "v9 + b.sum()", "v9 + views{j}(b, 1)"],
    "tall": ["v9 + self.a", "KEPT.push(self); v9", "v9 + self.m{j}()", "v9 + long{j}(self)"],
    # Each fresh by the other or by itself: too long for the stub to follow its effects.
    "turn": ["[a.length(), v9]", "a", "[v9]"],
    "small": ["n + 1", "low{j}(n)", "n + K{j}", "loops{j}(n)"],
}
TAIL = """fn takes_more{i}(xs : Array[Int]) -> Int { xs.length() }
fn pair_of{i}(n : Int) -> Pair { Pair::{ x: n + 2, y: n } }
fn reads_more{i}(xs : Array[Int]) -> Int { xs.length() * 2 }
fn fresh_more{i}(n : Int) -> Array[Int] { [n, n] }
fn hidden{i}(n : Int) -> Int { n * {i} }
fn copy_more{i}(v : Wide) -> Wide { v }
fn pick_more{i}(xs : Array[Array[Int]]) -> Array[Int] { xs[0] }
#no_io
fn proved_more{i}(n : Int) -> Int { n - {i} }
"""
# Threads and a lock, in a few files: one that has them is checked at every build.
LOCKS = """pub fn locks{i}(w : World, n : Int) -> Int {
  let total = Mutex::new(0)
  scope(w, fn(s : Scope) -> Unit {
    for _ in 0..<3 { spawn(s, fn() -> Unit { let got = { <locks> }; <holds> }) }
  })
  let guarded = Mutex::new([[n, 1]])
  guarded.with_lock(fn(xs : Array[Array[Int]]) -> Unit { ignore(takes{j}(pick{k}(xs), 0) + reads{l}(pick{l}(xs))) })
  total.lock()
}
"""
LONG = """fn long{i}(b : Big) -> Int {
<lines>  <long>
}
fn Big::tall{i}(self : Big) -> Int {
<lines>  <tall>
}
fn turn{i}(n : Int) -> Array[Int] {
<lines>  let a = fresh{i}(n - 1)
  <turn>
}
pub fn long_user{i}(b : Big) -> Int { if b.a > 99 { 0 } else { long{i}(b) + 1 } }
pub fn tall_user{i}(b : Big) -> Int { if b.a > 99 { 0 } else { b.tall{i}() + 1 } }
"""
# In the upper package each file also uses the lower one.
UPPER = """pub fn below{i}(n : Int) -> Int {
  let out : Array[lib::Big] = []
  let b = lib::big(n)
  lib::sink{j}(b, out) + lib::same{k}(n, 2) + lib::small{l}(n) + out.length() + lib::user{i}(n) + lib::long_user{j}(b) + lib::tall_user{k}(b)
}
"""


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, path)


def copytree_hl(src, dst):
    """Copy a read-only snapshot using hard links when possible."""
    os.makedirs(dst, exist_ok=True)
    for root, dirs, files in os.walk(src):
        rel = os.path.relpath(root, src)
        target_root = dst if rel == "." else os.path.join(dst, rel)
        for d in dirs:
            os.makedirs(os.path.join(target_root, d), exist_ok=True)
        for name in files:
            s = os.path.join(root, name)
            t = os.path.join(target_root, name)
            try:
                os.link(s, t)
            except OSError:
                shutil.copyfile(s, t)


# A unit is cut into slices by the lines of its functions: comments make these long.
WEIGHT = "  //\n" * 350


def has_locks(i):
    return i % 9 == 2


def source(pkg, i, forms, blank):
    # Long bodies, which the analyses of a package take as they were written.
    lines = "".join(f"  let v{n} = b.a + {n}\n" for n in range(70 if i % 4 == 1 else 20))
    text = "\n" * blank + FILE + TAIL + LONG.replace("<lines>", lines, 1).replace("<lines>", lines.replace("b.a", "self.a"), 1).replace("<lines>", lines.replace("b.a", "n")) + (UPPER if pkg == "mid" else "") + (LOCKS if has_locks(i) else "")
    for name in ("user", "small"):
        text = re.sub(r"(pub fn %s\{i\}\([^{\n]*\{)" % name, lambda m: m[1] + "\n" + WEIGHT, text)
    if i % 3 == 1:
        # A function on the line on which another ends, or on that of its attribute.
        text = re.sub(r"\n(fn (?:loops|calls|views|gen|cross|some)\{)", r"; \1", text).replace("#no_io\n", "#no_io ")
    text = re.sub(r"<(\w+)>", lambda m: FORMS[m[1]][forms[m[1]]], text)
    # A build does not parse the bodies of a file that stayed if they are on several lines
    # and cannot be inlined: so in every other file, with a loop in half of those.
    pad = "  let mut pad = 0\n  for q in 0..<3 { pad = pad + q }\n" if i % 4 == 3 else ""
    if i % 2:
        text = re.sub(r"(?m)^((?:pub )?fn .*?\) -> [^{\n]*\{) (.*) \}$", lambda m: f"{m[1]}\n{pad}  {m[2]}\n}}", text)
    near = {"i": i, "j": (i + 3) % FILES, "k": (i + 11) % FILES, "l": (i + 17) % FILES}
    return re.sub(r"\{([ijkl])\}", lambda m: str(near[m[1]]), text)


def manifest(name, *deps):
    write(os.path.join(TMP, "src", name, "pion.toml"), f'[package]\nname = "{name}"\nversion = "0.1.0"\n\n[dependencies]\n'
          + "".join(f'{d} = {{ path = "../{d}" }}\n' for d in deps))


def _seed_ccver(cache_dir):
    if os.environ.get("TOOLCHAINS"):
        return
    seed = os.environ.get("PION_E2E_CCVER_SEED", "")
    if not seed or not os.path.isdir(seed):
        return
    dst = os.path.join(cache_dir, "ccver")
    if os.path.exists(dst):
        return
    try:
        os.makedirs(dst, exist_ok=True)
        for name in os.listdir(seed):
            sp = os.path.join(seed, name)
            dp = os.path.join(dst, name)
            if not os.path.isfile(sp) or os.path.islink(sp) or os.path.exists(dp):
                continue
            tmp = dp + f".tmp.{os.getpid()}"
            shutil.copyfile(sp, tmp)
            os.replace(tmp, dp)
    except OSError:
        pass


def build(tree, cache, out, jobs):
    _seed_ccver(cache)
    env = dict(os.environ, PION_CACHE_DIR=cache, PION_CAS_TRACE="1", PION_NO_PROVENANCE="1")
    done = subprocess.run([PIONC, "build", "--release", "--jobs", str(jobs), "-o", out, "app"], cwd=tree, env=env, capture_output=True, text=True)
    if done.returncode:
        return None, done.stdout + done.stderr
    return re.findall(r"^\[cas\] (?:units|checked|slices)=.*", done.stderr, re.M), ""


_REC_CACHE = {}


def records(cache, use_cache=False):
    found = {}
    for path in glob.glob(os.path.join(cache, "usig", "*.rec")):
        key = None
        if use_cache:
            st = os.stat(path)
            key = (path, st.st_ino, st.st_mtime_ns, st.st_size)
            cached = _REC_CACHE.get(key)
            if cached is not None:
                found.update(cached)
                continue
        with open(path, "rb") as f:
            data = f.read()
        parsed = {}
        at = data.index(b"\n") + 1
        while data[at:at + 4] != b"end\n":
            end = data.index(b"\n", at)
            name, size = data[at:end].decode().rsplit(" ", 1)
            at = end + 1 + int(size) + 1
            parsed[name] = data[end + 1:at - 1]
        if key is not None:
            _REC_CACHE[key] = parsed
        found.update(parsed)
    return found


def same_record(name, warm, cold):
    """Whether two records say the same. What a package knows of its functions
    (the `H` rows of `.asks`, and `#fact` rows) may hold more in the warm one, left from
    questions that an edit took away, but all that the cold one knows, and no other
    answer; a `#fact` row with the same answers rests on the same. `N` counts the rows."""
    if warm is None or not name.endswith(".asks"):
        return warm == cold
    known, rows, rest, said = [], [], [], []
    for body in (warm, cold):
        lines = body.split(b"\n")
        known.append(dict(fact for row in lines if is_fact(row) for fact in facts(row)))
        rows.append([row for row in lines if row[:1] == b"H"])
        said.append({row.split(b"|")[0]: (marks(row), row) for row in lines if is_fact(row)})
        n = sum(row[:1] in COUNTED for row in lines if row)
        if [int(row[1:]) for row in lines if row[:1] == b"N"] != ([n] if n else []):
            return False
        rest.append([row for row in lines if row[:1] not in (b"H", b"N") and not is_fact(row)])
    if any(of in said[0] and said[0][of][0] == mine[0] and said[0][of] != mine for of, mine in said[1].items()):
        return False
    return (rest[0] == rest[1] and known[1].items() <= known[0].items() and len(rows[0]) == len(rows[1])
            and all(set(c[1:].split()) <= set(w[1:].split()) for w, c in zip(*rows))
            and not any(opposite(fact) in w[1:].split() for w in rows[0] for fact in w[1:].split()))


# The rows of a record that its `N` counts.
COUNTED = tuple(bytes([c]) for c in b"DEGHMOPST")


def marks(row):
    return [field for field in row.split(b"|")[1:] if field[1:2] == b"="]


def is_fact(row):
    return re.match(rb"E\d+ #fact ", row) is not None


def facts(row):
    """What a `#fact` row says: each mark that is not `?`, and what each answer rests on."""
    of, *fields = row.split(b"|")
    for field in fields:
        if field[1:2] == b"=":
            yield from (((of, field[:1], i), mark) for i, mark in enumerate(field[2:].decode()) if mark != "?")
        else:
            yield from (((of, part), "") for part in field.split(b";") if part)


def opposite(fact):
    """The fact `<function><+ or -><kind>` with the other answer."""
    at = max(fact.rfind(b"+"), fact.rfind(b"-"))
    return fact[:at] + (b"-" if fact[at:at + 1] == b"+" else b"+") + fact[at + 1:]


def judge(step, warm):
    """What an empty cache gives for the sources of `step`, against `warm`."""
    tree, cache, out = (os.path.join(TMP, f"{n}{step}") for n in ("tree", "cold", "cold_out"))
    said, err = build(tree, cache, out, 1)
    if said is None:
        return f"does not build from an empty cache: {err[:1500]}"
    bad = []
    with open(out, "rb") as f:
        if f.read() != warm["program"]:
            bad.append("the program")
    count = 0
    for sub in ("sig", "obj"):
        for path in glob.glob(os.path.join(cache, sub, "*")):
            name = os.path.join(sub, os.path.basename(path))
            if not name.endswith((".pionstub", ".pionsig", ".sig", ".o", ".objs")):
                continue
            count += 1
            with open(path, "rb") as f:
                if warm["files"].get(name) != f.read():
                    bad.append(name)
    now = records(cache)
    for name, body in now.items():
        count += 1
        if not same_record(name, warm["records"].get(name), body):
            bad.append(name)
    # Nothing is kept about a function that is gone.
    there = warm["there"]
    for name, body in warm["records"].items():
        if name in now and name.endswith(".asks"):
            of = {re.split(r"[+-]", fact)[0].split(":")[-1] for row in re.findall(rb"(?m)^H.*$", body) for fact in row.decode()[1:].split()}
            bad += [f"{name} knows of {fn}" for fn in sorted(of - there)]
    ran = subprocess.run([out], capture_output=True, text=True)
    if ran.returncode:
        bad.append(f"the program ends with {ran.returncode}: {ran.stderr[:300]}")
    shutil.rmtree(cache)
    shutil.rmtree(tree)
    os.remove(out)
    warm["compared"] = count
    return "differ: " + ", ".join(bad[:8]) if bad else ""


def held(cache):
    """The warm cache as it is now. An entry never changes, so each is read once."""
    for sub in ("sig", "obj"):
        for path in glob.glob(os.path.join(cache, sub, "*")):
            name = os.path.join(sub, os.path.basename(path))
            if name not in KEPT and name.endswith((".pionstub", ".pionsig", ".sig", ".o", ".objs")):
                with open(path, "rb") as f:
                    KEPT[name] = f.read()
    return dict(KEPT)


KEPT = {}


def usable_cpus():
    try:
        n = len(os.sched_getaffinity(0))
    except AttributeError:
        n = os.cpu_count() or 1
    try:
        q, p = open("/sys/fs/cgroup/cpu.max").read().split()[:2]
        if q != "max":
            n = min(n, max(1, int(q) // int(p)))
    except (OSError, ValueError):
        pass
    return max(1, n)


def main():
    rng = random.Random(SEED)
    src = os.path.join(TMP, "src")
    state = {(p, i): {k: 0 for k in FORMS} for p in ("lib", "mid") for i in range(FILES)}
    blanks = dict.fromkeys(state, 0)
    for name, deps in (("lib", ()), ("mid", ("lib",)), ("side", ()), ("other", ()), ("app", ("lib", "mid", "side", "other"))):
        manifest(name, *deps)
    for p in ("lib", "mid"):
        write(os.path.join(src, p, "src", "head.pion"), ('import "lib"\n' if p == "mid" else "") + HEAD + "let KEPT : Array[Big] = []\nlet WIDE : Array[Wide] = []\n")
        for i in range(FILES):
            write(os.path.join(src, p, "src", f"f{i:02}.pion"), ('import "lib"\n' if p == "mid" else "") + source(p, i, state[p, i], 0))
    pad = "// Work enough for a worker of its own.\n" * 80
    small = {"side": 1, "other": 1}
    for p in small:
        write(os.path.join(src, p, "src", "a.pion"), f"pub fn more(n : Int) -> Int {{ n + 1 }}\n{pad}")
    calls = "\n".join(f"  s = s + lib::user{i}(s % 7) + mid::user{i}(s % 5) + mid::below{i}(s % 3)" for i in range(FILES))
    calls += "".join(f"\n  s = s + lib::locks{i}(w, s % 7) + mid::locks{i}(w, s % 5)" for i in range(FILES) if has_locks(i))
    write(os.path.join(src, "app", "src", "main.pion"),
          f'import "lib"\nimport "mid"\nimport "side"\nimport "other"\n\nfn main(w : World) -> Unit {{\n  let mut s = side::more(1) + other::more(2)\n{calls}\n  io_println(w, s.to_string())\n}}\n')
    FN_RE = re.compile(r"\bfn (?:\w+::)?(\w+)")
    there_by_file = {}
    for path in glob.glob(os.path.join(src, "**", "*.pion"), recursive=True):
        with open(path, encoding="utf-8") as f:
            there_by_file[path] = frozenset(FN_RE.findall(f.read()))
    said, err = build(src, WARM, os.path.join(TMP, "warm_out"), 4)
    if said is None:
        sys.exit(f"FAIL: the first build: {err[:2000]}")
    whole = taken = units = spared = slices = 0
    fails = []
    env_workers = os.environ.get("PION_PKG_UNITS_WORKERS", "").strip()
    if env_workers.isdigit() and int(env_workers) >= 1:
        shadow_workers = int(env_workers)
    else:
        shadow_workers = max(1, min(4, usable_cpus() // 2))
    with ThreadPoolExecutor(shadow_workers) as pool:
        waiting = []
        for step in range(EDITS):
            what = []
            for _ in range(rng.choice((1, 1, 1, 2, 3))):
                at = (rng.choice(("lib", "lib", "mid")), rng.randrange(FILES))
                fpath = os.path.join(src, at[0], "src", f"f{at[1]:02}.pion")
                if rng.random() < 0.1:
                    blanks[at] += 1
                    what.append(f"{at[0]}/f{at[1]:02} a blank line")
                else:
                    slot = rng.choice([s for s in FORMS if has_locks(at[1]) or s not in ("locks", "holds")])
                    state[at][slot] = (state[at][slot] + rng.randrange(1, len(FORMS[slot]))) % len(FORMS[slot])
                    what.append(f"{at[0]}/f{at[1]:02} {slot} `{FORMS[slot][state[at][slot]]}`")
                ftext = ('import "lib"\n' if at[0] == "mid" else "") + source(at[0], at[1], state[at], blanks[at])
                write(fpath, ftext)
                there_by_file[fpath] = frozenset(FN_RE.findall(ftext))
            if rng.random() < 0.3:
                for p in small:
                    small[p] += 1
                    fpath = os.path.join(src, p, "src", "a.pion")
                    ftext = f"pub fn more(n : Int) -> Int {{ n + {small[p]} }}\n{pad}"
                    write(fpath, ftext)
                    there_by_file[fpath] = frozenset(FN_RE.findall(ftext))
            jobs = JOBS[step % len(JOBS)]
            said, err = build(src, WARM, os.path.join(TMP, "warm_out"), jobs)
            label = f"edit {step} (seed {SEED}, --jobs {jobs}): " + "; ".join(what)
            if said is None:
                sys.exit(f"FAIL {label}: warm build: {err[:2000]}\nReproduce with: PION_SHADOW_SEED={SEED}")
            for m in re.finditer(r"units=\S+ made=(\d+)/(\d+)", " ".join(said)):
                units += int(m[2])
                taken += int(m[2]) - int(m[1])
            for m in re.finditer(r"slices=\S+ made=(\d+)/(\d+)", " ".join(said)):
                slices += int(m[2])
                spared += int(m[2]) - int(m[1])
            whole += len(re.findall("whole:", " ".join(said)))
            copytree_hl(src, os.path.join(TMP, f"tree{step}"))
            there = frozenset().union(*there_by_file.values())
            with open(os.path.join(TMP, "warm_out"), "rb") as f:
                warm = {"program": f.read(), "files": held(WARM), "records": records(WARM, use_cache=True), "there": there}
            waiting.append((label, said, warm, pool.submit(judge, step, warm)))
        compared = 0
        for label, said, warm, verdict in waiting:
            if verdict.result():
                fails.append(f"{label} {said}: {verdict.result()}")
            compared += warm.get("compared", 0)
    if fails:
        sys.exit("FAIL shadow:\n" + "\n".join(fails[:10]) + f"\n{len(fails)} of {EDITS} edits\nReproduce with: PION_SHADOW_SEED={SEED}")
    if not spared:
        sys.exit(f"FAIL shadow: no slice was taken from an earlier build\nReproduce with: PION_SHADOW_SEED={SEED}")
    print(f"PASS shadow: {EDITS} edits (seed {SEED}), {taken} of {units} units taken from earlier builds, {spared} of {slices} slices of the others, {whole} whole checks, "
          f"{compared} entries compared, 0 differ")


main()
