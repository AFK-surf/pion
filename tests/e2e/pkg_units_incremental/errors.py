"""The diagnostics of an edit: errors.py <pionc> <empty dir>.

Each case is a file that uses another and an edit of the other one. The first is
in error after it, or is again right, though it did not change: a warm build says
the same, byte for byte, as one from an empty cache."""
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

PIONC, TMP = sys.argv[1:]
HEAD = """struct Pt { x : Int, s : Array[Int] }
struct Own { x : Int }
impl Eq for Own { fn equal(self : Own, other : Own) -> Bool { LOG.push(self.x); self.x == other.x } }
trait Named { fn name(self : Self) -> String }
impl Named for Pt { fn name(self : Pt) -> String { named(self) } }
let LOG : Array[Int] = []
let KEPT : Bytes = Bytes::new(1)
let SINK : Array[Bytes] = []
"""
SPAWN = "pub fn {n}_go(w : World) -> Unit {{ scope(w, fn(s : Scope) -> Unit {{ spawn(s, {f}) }}) }}\n"
CASES = [
    # name, the file that uses, the one edited, a text there, the text after, the code
    ("eq", "pub fn eq_u(p : Pt) -> Int { eq_f(p, p) }\n",
     "fn eq_f[T](a : T, b : T) -> Int { let _ = b; let c = [a]; c.length() }\n", "c.length()", "if a == b { 1 } else { c.length() }", "E_TYPE_MISMATCH"),
    ("eq2", "pub fn eq2_u(p : Pt) -> Int { eq2_g(p, p) }\n",
     "fn eq2_g[T](a : T, b : T) -> Int { eq2_f(a, b) }\nfn eq2_f[T](a : T, b : T) -> Int { let c = [a, b]; c.length() }\n",
     "c.length()", "if a == b { 1 } else { c.length() }", "E_TYPE_MISMATCH"),
    ("num", "pub fn num_u(s : String) -> Int { num_f(s).length() }\n",
     "fn num_f[T](a : T) -> Array[T] { [a] }\n", "[a]", "[a * a]", "E_TYPE_MISMATCH"),
    ("key", "pub fn key_u(p : Pt) -> Int { key_f(p) }\n",
     "fn key_f[T](a : T) -> Int { let c = [a]; c.length() }\n",
     "c.length()", "{ let m : Map[T, Int] = Map([]); m.length() + c.length() }", "E_MAP_KEY_TYPE"),
    ("keyb", "pub fn keyb_u(p : Pt) -> Int { keyb_f(p, 9) }\n",
     "fn keyb_f[T](a : T, n : Int) -> Int { let c = [a]; let mut i = n; while i > 9 { i = i / 3; c.push(a) }; if i > 99 { panic(\"no\") }; 1 }\n",
     "; 1 }", "; let m : Map[T, Int] = Map([]); m.length() + c.length() }", "E_MAP_KEY_TYPE"),
    ("key2", "pub fn key2_u(p : Pt) -> Int { key2_g(p, 9) }\n",
     "fn key2_f[T](a : T, n : Int) -> Int { let c = [a]; let mut i = n; while i > 9 { i = i / 3; c.push(a) }; if i > 99 { panic(\"no\") }; 1 }\n",
     "; 1 }", "; let m : Map[T, Int] = Map([]); m.length() + c.length() }", "E_MAP_KEY_TYPE"),
    ("key3", "fn key3_u(p : Pt) -> Int { key3_f(p) }\n",
     "fn key3_f[T](a : T) -> Int { let c = [a]; c.length() }\n",
     "c.length()", "{ let m : Map[T, Int] = Map([]); m.length() + c.length() }", "E_MAP_KEY_TYPE"),
    ("key4", "test \"t\" { let _ = key4_f(Pt::{ x: 1, s: [] }) }\n",
     "fn key4_f[T](a : T) -> Int { let c = [a]; c.length() }\n",
     "c.length()", "{ let m : Map[T, Int] = Map([]); m.length() + c.length() }", "E_MAP_KEY_TYPE"),
    ("num2", "pub fn num2_u(s : String) -> Int { num2_f(s, 9).length() }\n",
     "fn num2_f[T](a : T, n : Int) -> Array[T] { let c = [a]; let mut i = n; while i > 9 { i = i / 3; c.push(a) }; c }\n", "i / 3; c.push(a)", "i / 3; c.push(a * a)", "E_TYPE_MISMATCH"),
    ("mg", SPAWN.format(n="mg", f="fn() -> Unit { mg_f(1) }"),
     "fn mg_f(i : Int) -> Unit { mg_g(i) }\nfn mg_g(i : Int) -> Unit { ignore(i) }\n", "{ ignore(i) }", "{ LOG.push(i) }", "E_NOT_SEND"),
    ("mg2", SPAWN.format(n="mg2", f="mg2_a"),
     "fn mg2_f(i : Int) -> Unit { ignore(i) }\n", "{ ignore(i) }", "{ LOG.push(i) }", "E_NOT_SEND"),
    ("mgfn", SPAWN.format(n="mgfn", f="fn() -> Unit { let f = mgfn_f(); f(1) }"),
     "fn mgfn_f() -> (Int) -> Unit { fn(i) { ignore(i) } }\n", "ignore(i)", "LOG.push(i)", "E_NOT_SEND"),
    ("mgeq", SPAWN.format(n="mgeq", f="fn() -> Unit { let _ = mgeq_f(Own::{ x: 1 }) }"),
     "fn mgeq_f(o : Own) -> Bool { o.x == 1 }\n", "o.x == 1", "o == o", "E_NOT_SEND"),
    ("mgdyn", SPAWN.format(n="mgdyn", f="fn() -> Unit { let _ = mgdyn_f(1) }"),
     "fn mgdyn_f(n : Int) -> Int { let p = Pt::{ x: n, s: [] }; p.name().length() }\nfn named(p : Pt) -> String { p.x.to_string() }\n",
     "p.x.to_string()", "LOG.push(p.x); \"\"", "E_NOT_SEND"),
    ("lock", "pub fn lock_u(m : Mutex[Int]) -> Unit { m.with_lock(fn(g : Int) -> Unit { ignore(g + lock_f(1)) }) }\n"
     + SPAWN.format(n="lock", f="fn() -> Unit { let _ = lock_f(1) }"),
     "fn lock_f(i : Int) -> Int { i }\n", "{ i }", "{ LOG.push(i); i }", "E_NOT_SEND"),
    ("move", "pub fn move_u() -> Mutex[Array[Int]] { Mutex::new(move_f(3)) }\n",
     "fn move_f(n : Int) -> Array[Int] { [n] }\n", "[n]", "LOG.push(n); LOG", "E_NOT_SEND"),
    ("fact", "pub fn fact_u() -> Unit { let _ = Mutex::new(fact_f()) }\n",
     "fn fact_f() -> Bytes { fact_g() }\nfn fact_g() -> Bytes { Bytes::new(2) }\n", "Bytes::new(2)", "KEPT", "E_NOT_SEND"),
    ("factb", "pub fn factb_u() -> Unit { let mut b = Bytes::new(1); factb_f(b, 1); let _ = Mutex::new(move b) }\n",
     "fn factb_f(b : Bytes, n : Int) -> Unit { ignore(b.length() + n) }\n", "ignore(b.length() + n)", "SINK.push(b); ignore(n)", "E_NOT_SEND"),
    ("cycle", "let CYCLE_K : Int = cycle_f(1)\npub fn cycle_u() -> Int { CYCLE_K }\n",
     "fn cycle_f(n : Int) -> Int { n + 1 }\n", "n + 1", "n + CYCLE_K", "E_CONST_CYCLE"),
    ("decl", "pub fn decl_u() -> Int { decl_f(1) }\n",
     "fn decl_f(n : Int) -> Int { n }\n", "(n : Int) -> Int { n }", "(n : String) -> Int { n.length() }", "E_TYPE_MISMATCH"),
    ("field", "pub fn field_u(p : Fld) -> Int { p.a }\n", "pub struct Fld { a : Int }\n", "a : Int", "b : Int", "E_"),
    ("own", "pub fn own_u() -> Int { own_f(1) }\n", "fn own_f(n : Int) -> Int { n }\n", "{ n }", "{ m }", "E_TYPE_MISMATCH"),
]
BELIEVED = {"type": 'n + "4"', "name": "n + nowhere", "match": "match n { Some(m) => m; None => 0 }"}
ALONE = {
    "mg2": "fn mg2_a() -> Unit { mg2_f(2) }\n",
    "key2": "fn key2_g[T](a : T, n : Int) -> Int { let mut i = n; while i > 9 { i = i / 3 }; if i > 99 { panic(\"no\") }; key2_f(a, i) }\n",
}


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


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


def build(root, cache, jobs, **more):
    _seed_ccver(cache)
    env = dict(os.environ, PION_CACHE_DIR=cache, PION_CAS_TRACE="1", PION_NO_PROVENANCE="1", **more)
    out = os.path.join(root, "out")
    if os.path.exists(out):
        os.remove(out)
    done = subprocess.run([PIONC, "build", "--release", "--jobs", str(jobs), "-o", out, "app"], cwd=root, env=env, capture_output=True, text=True)
    trace = "\n".join(re.findall(r"^\[cas\] checked=(?:lib|mid).*", done.stderr, re.M))
    said = done.stdout + "".join(l for l in done.stderr.splitlines(True) if not l.startswith("[cas]"))
    program = b""
    if done.returncode == 0:
        with open(out, "rb") as f:
            program = f.read()
    return (done.returncode, said, program), trace


def case(at):
    name, user, other, old, new, code = CASES[at]
    root = os.path.join(TMP, name)
    lib = os.path.join(root, "lib", "src")
    write(os.path.join(root, "lib", "pion.toml"), '[package]\nname = "lib"\nversion = "0.1.0"\n')
    write(os.path.join(root, "app", "pion.toml"),
          '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nlib = { path = "../lib" }\n')
    write(os.path.join(root, "app", "src", "main.pion"), 'import "lib"\n\nfn main(w : World) -> Unit { io_println(w, lib::part0(1).to_string()) }\n')
    write(os.path.join(lib, "head.pion"), HEAD + ("" if name == "mgdyn" else "fn named(p : Pt) -> String { p.x.to_string() }\n"))
    for i in range(20):
        write(os.path.join(lib, f"part{i:02}.pion"), f"pub fn part{i}(n : Int) -> Int {{ n + {i} }}\n")
    write(os.path.join(lib, "user.pion"), user)
    write(os.path.join(lib, "other.pion"), other)
    if name in ALONE:
        write(os.path.join(lib, "between.pion"), ALONE[name])
    warm = os.path.join(root, "warm")
    fails = []
    said, _ = build(root, warm, 2)
    if said[0]:
        return [f"{name}: the first build: {said[1]}"], ""
    after = other.replace(old, new)
    assert after != other, name
    trace = ""
    for step, text in enumerate((after, other + "\n", after.replace("\n", " \n", 1))):
        write(os.path.join(lib, "other.pion"), text)
        got, how = build(root, warm, 1 + step)
        want, _ = build(root, os.path.join(root, f"cold{step}"), 2)
        trace += f"  {name} {step}: {how or 'no line'}\n"
        if (code in want[1]) != (step != 1):
            fails.append(f"{name} {step}: expected {code}, a full check says: {want[1] or 'nothing'}")
        if got != want:
            fails.append(f"{name} {step} ({how}): warm {got[:2]}\n   full {want[:2]}")
    return fails, trace


def forge(cache, old, new):
    """Every record vouches for the text `new` as it does for `old`."""
    for path in glob.glob(os.path.join(cache, "usig", "*.rec")):
        with open(path, "rb") as f:
            data = f.read()
        with open(path, "wb") as f:
            f.write(data.replace(*(b"\nF" + hashlib.sha256(t.encode()).hexdigest().encode() for t in (old, new))))


def believed(what):
    """A record that vouches for a body that is in error, whether or not code can be
    made of it: found when code is made of the body, the package is then checked as
    from an empty cache. The workers, forked (--jobs 2) or started (--jobs 8), go on
    with it."""
    jobs, kind = what
    root = os.path.join(TMP, f"believed{jobs}_{kind}")
    lib = os.path.join(root, "lib", "src")
    write(os.path.join(root, "lib", "pion.toml"), '[package]\nname = "lib"\nversion = "0.1.0"\n')
    write(os.path.join(root, "app", "pion.toml"),
          '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nlib = { path = "../lib" }\nside = { path = "../side" }\n')
    write(os.path.join(root, "side", "pion.toml"), '[package]\nname = "side"\nversion = "0.1.0"\n')
    write(os.path.join(root, "app", "src", "main.pion"), 'import "lib"\nimport "side"\n\nfn main(w : World) -> Unit { io_println(w, lib::part0(side::more(1)).to_string()) }\n')

    def side(n):
        write(os.path.join(root, "side", "src", "side.pion"), f"pub fn more(n : Int) -> Int {{ n + {n} }}\n" + "// Work for two workers.\n" * 200)

    side(1)

    def part(i, body):
        text = f"pub fn part{i}(n : Int) -> Int {{ {body} }}\n"
        write(os.path.join(lib, f"part{i:02}.pion"), text)
        return text

    old = [part(i, f"n + {i}") for i in range(24)]
    warm = os.path.join(root, "warm")
    said, _ = build(root, warm, jobs)
    if said[0]:
        return [f"believed {kind}: the first build: {said[1]}"], ""
    forge(warm, old[4], part(4, BELIEVED[kind]))
    # The unit of the two files is made again for the first of them.
    part(3, "n + 33")
    side(2)
    metrics = os.path.join(root, "metrics")
    more = {"PION_SCALE_METRICS_OUT": metrics}
    if jobs == 8:
        more["PION_WS_PAR_MIN_PKG_BYTES"] = "1"
    got, how = build(root, warm, jobs, **more)
    want, _ = build(root, os.path.join(root, "cold"), 2)
    fails = [] if got == want and "E_" in want[1] and "files=1/" in how else [f"believed {kind}, --jobs {jobs} ({how}): warm {got[:2]}\n   full {want[:2]}"]
    if not os.path.exists(metrics):
        return fails + [f"believed {kind}, --jobs {jobs}: the build stopped"], ""
    with open(metrics, encoding="utf-8") as f:
        ran = [m for m in map(json.loads, f) if "serial_fallback_reason" in m and m["dag_total_pkgs"]][-1]
    if jobs > 1 and (ran["serial_fallback_reason"] != "none" or ran["dag_worker_dispatched"] == 0):
        fails.append(f"believed {kind}, --jobs {jobs}: the workers stopped: {ran}")
    return fails, f"  believed {kind}, --jobs {jobs}: {how}\n"


def sink_project(name):
    """An app that builds an object and gives it to `lib::sink`, which keeps it or not."""
    root = os.path.join(TMP, name)
    lib = os.path.join(root, "lib", "src")
    write(os.path.join(root, "lib", "pion.toml"), '[package]\nname = "lib"\nversion = "0.1.0"\n')
    write(os.path.join(root, "app", "pion.toml"),
          '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nlib = { path = "../lib" }\n')
    fields = [f"f{i}" for i in range(12)]
    write(os.path.join(lib, "head.pion"),
          "pub struct Big { " + ", ".join(f"pub {f} : Int" for f in fields) + ", pub name : String }\n"
          "pub fn make(n : Int) -> Big { Big::{ " + ", ".join(f"{f}: n" for f in fields) + ', name: "b" + n.to_string() } }\n'
          "fn Big::sum(self : Big) -> Int { let mut s = 0; for i in 0..<self.f3 { s = s + self.f4 * i }; s }\n"
          "fn hidden(n : Int) -> Int { n * 3 }\n")
    for i in range(20):
        write(os.path.join(lib, f"part{i:02}.pion"), f"pub fn part{i}(n : Int) -> Int {{ n + {i} }}\n")
    write(os.path.join(root, "app", "src", "main.pion"), """import "lib"
fn fill(out : Array[lib::Big]) -> Int {
  let mut s = 0
  for i in 0..<40 { let b = lib::Big::{ ..lib::make(i), f1: i + 1 }; s = s + lib::sink(b, out) }
  s
}
fn main(w : World) -> Unit {
  let out : Array[lib::Big] = []
  let s = fill(out) + lib::gen_work(1, 1)
  let mut t = 0
  for b in out { t = t + b.f1 + b.name.length() }
  io_println(w, s.to_string() + " " + t.to_string())
}
""")
    keeps = "pub fn sink(bx : Big, out : Array[Big]) -> Int { let b = make(1); out.push(b); bx.sum() + b.f0 }\n"
    plain = "pub fn[T : Eq] gen_work(a : T, b : T) -> Int { if a == b { 1 } else { 2 } }\n"
    leaks = keeps.replace("push(b)", "push(bx)")
    return root, lib, keeps, leaks, plain


def early(jobs):
    """A record that vouches for a stub that no longer holds and for a body in error.
    Those that wait for the package are not given the stub before its code is made,
    which finds the error: nothing is built from it."""
    root, lib, keeps, leaks, plain = sink_project(f"early{jobs}")
    write(os.path.join(root, "side", "pion.toml"), '[package]\nname = "side"\nversion = "0.1.0"\n')
    write(os.path.join(root, "app", "pion.toml"), '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\n'
          'lib = { path = "../lib" }\nmid = { path = "../mid" }\nside = { path = "../side" }\n')
    write(os.path.join(root, "mid", "pion.toml"), '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nlib = { path = "../lib" }\n')
    main = os.path.join(root, "app", "src", "main.pion")
    with open(main, encoding="utf-8") as f:
        text = f.read()
    head, fill, rest = re.split(r"(?s)(fn fill.*?\n}\n)", text)
    write(os.path.join(root, "mid", "src", "mid.pion"), head + "pub " + fill)
    write(main, head + 'import "mid"\nimport "side"\n' + rest.replace("fill(out)", "side::more(mid::fill(out))"))
    side, other = os.path.join(root, "side", "src", "side.pion"), os.path.join(lib, "other.pion")
    more = "pub fn more(n : Int) -> Int { n }\n"
    write(side, more)
    last = os.path.join(lib, "part19.pion")
    good = "pub fn part19(n : Int) -> Int { n + 19 }\n"
    recs, warm = [], os.path.join(root, "warm")
    for cache, text in ((os.path.join(root, "leaks"), leaks + plain), (warm, keeps + plain)):
        write(other, text)
        said, _ = build(root, cache, 2)
        if said[0]:
            return [f"early, --jobs {jobs}: the first build: {said[1]}"], ""
        path = glob.glob(os.path.join(cache, "usig", "*.rec"))[0]
        with open(path, encoding="utf-8") as f:
            recs.append(f.read())
    # What the record of the one says of the file, in that of the other.
    new, old = recs
    at = [l.split(" ")[1] for l in old.splitlines() if l.startswith("F")].index("src/other.pion")
    text = old
    for kind in "FS":
        was, now = ([l for l in rec.splitlines() if l.startswith(kind)][at] for rec in (old, new))
        text = text.replace("\n" + was + "\n", "\n" + now + "\n")
    write(path, re.sub(r"(\.asks )(\d+)\n", lambda m: f"{m[1]}{int(m[2]) + len(text) - len(old)}\n", text, count=1))
    bad = good.replace("19 }", '"19" }')
    write(last, bad)
    forge(warm, good, bad)
    write(other, leaks + plain)
    # The unit of the two files is made again for another one of it, and there is work for two.
    write(os.path.join(lib, "part18.pion"), "pub fn part18(n : Int) -> Int { n + 81 }\n")
    write(side, more + "// Work for two workers.\n" * 200)

    def mids():
        out = 0
        for path in glob.glob(os.path.join(warm, "sig", "*.pionstub")):
            with open(path, encoding="utf-8") as f:
                out += "pub fn fill(" in f.read()
        return out

    had = mids()
    got, how = build(root, warm, jobs)
    want, _ = build(root, os.path.join(root, "cold"), 2)
    fails = [] if got == want and "E_" in want[1] and "files=1/" in how else [f"early, --jobs {jobs} ({how}): warm {got[:2]}\n   full {want[:2]}"]
    if had != 1 or mids() != had:
        fails.append(f"early, --jobs {jobs}: a package was built from a stub that does not hold ({had}, {mids()})")
    return fails, f"  early, --jobs {jobs}: {how}\n"


def stubs():
    """A body edit that leaves the direct effects, the purity and the syntactic masks
    alone, but not what the stub says for other packages: which parameters a caller
    may keep on its stack, and which private functions it describes."""
    root, lib, keeps, leaks, plain = sink_project("stubs")
    calls = plain.replace("{ 1 }", "{ hidden(1) }")
    fails, trace = [], ""
    for name, one, two in (("sink", keeps + plain, leaks + plain), ("gen_work", keeps + plain, keeps + calls)):
        for way, first, then in (("on", one, two), ("off", two, one)):
            warm = os.path.join(root, f"{name}_{way}")
            write(os.path.join(lib, "other.pion"), first)
            said, _ = build(root, warm, 2)
            write(os.path.join(lib, "other.pion"), then)
            got, how = build(root, warm, 2)
            cold = os.path.join(root, f"{name}_{way}_cold")
            want, _ = build(root, cold, 2)
            trace += f"  stubs {name} {way}: {how or 'no line'}\n"
            if said[0] or want[0] or got != want:
                fails.append(f"stubs {name} {way} ({how}): another program than from an empty cache {said[:2]} {got[:2]} {want[:2]}")
            for path in glob.glob(os.path.join(cold, "sig", "*.pionstub")):
                with open(path, "rb") as f:
                    text = f.read()
                have = b""
                if os.path.exists(path.replace(cold, warm)):
                    with open(path.replace(cold, warm), "rb") as f:
                        have = f.read()
                if have != text:
                    fails.append(f"stubs {name} {way} ({how}): another stub than from an empty cache")
    return fails, trace


def below():
    """What a thread reaches in the package below changes while the package that starts
    it has only an edit of its own that says nothing of it: the next build says what one
    from an empty cache says."""
    root = os.path.join(TMP, "below")
    mid = os.path.join(root, "mid", "src")
    for name, deps in (("low", ()), ("mid", ("low",)), ("app", ("low", "mid"))):
        write(os.path.join(root, name, "pion.toml"), f'[package]\nname = "{name}"\nversion = "0.1.0"\n\n[dependencies]\n'
              + "".join(f'{d} = {{ path = "../{d}" }}\n' for d in deps))
    write(os.path.join(root, "app", "src", "main.pion"), 'import "low"\nimport "mid"\n\nfn main(w : World) -> Unit { mid::start(w); io_println(w, (mid::part0(1) + low::seen()).to_string()) }\n')
    for i in range(20):
        write(os.path.join(mid, f"part{i:02}.pion"), f"pub fn part{i}(n : Int) -> Int {{ n + {i} }}\n")
    write(os.path.join(mid, "head.pion"), "let MINE : Array[Int] = []\npub fn mine(n : Int) -> Int { MINE.push(n); MINE.length() }\n")
    write(os.path.join(mid, "between.pion"), 'import "low"\nfn between(n : Int) -> Unit { low::note(n) }\n')
    quiet, loud = "ignore(n)", "LOG.push(n)"
    starts, waits = "spawn(s, fn() -> Unit { between(1) })", "between(1); ignore(s)"
    fails, trace = [], ""
    # What `low::hidden` does, whether a thread runs what leads there, and if that is an error.
    for step, (does, runs, bad) in enumerate(((quiet, starts, False), (loud, starts, True), (quiet, starts, False),
                                              (loud, waits, False), (loud, starts, True), (quiet, waits, False), (quiet, starts, False))):
        write(os.path.join(root, "low", "src", "low.pion"),
              f"let LOG : Array[Int] = []\nfn hidden(n : Int) -> Unit {{ {does} }}\npub fn note(n : Int) -> Unit {{ hidden(n) }}\npub fn seen() -> Int {{ LOG.length() }}\n")
        write(os.path.join(mid, "user.pion"), f"pub fn start(w : World) -> Unit {{ scope(w, fn(s : Scope) -> Unit {{ {runs} }}) }}\n")
        write(os.path.join(mid, "part03.pion"), f"pub fn part3(n : Int) -> Int {{ n + {step} }}\n")
        got, how = build(root, os.path.join(root, "warm"), 1 + step % 3)
        want, _ = build(root, os.path.join(root, f"cold{step}"), 2)
        trace += f"  below {step}: {how or 'no line'}\n"
        if got != want or ("E_NOT_SEND" in want[1]) != bad or (want[0] != 0) != bad:
            fails.append(f"below {step}: warm {got[:2]}\n   full {want[:2]}")
    return fails, trace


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
    workers = max(1, min(3, usable_cpus() // 2))
    with ThreadPoolExecutor(workers) as pool:
        done = list(pool.map(case, range(len(CASES)))) + list(pool.map(believed, [(1, "match"), (1, "type"), (2, "name"), (2, "type"), (8, "match"), (8, "type")])) + list(pool.map(early, (2, 8))) + [below(), stubs()]
    if os.environ.get("PION_UNITS_SHOW"):
        print("".join(t for _, t in done), end="")
    fails = [f for fs, _ in done for f in fs]
    if fails:
        sys.exit("FAIL: " + "\n".join(fails))
    print(f"PASS pkg_units_incremental: {len(CASES)} errors of files that did not change")


main()
