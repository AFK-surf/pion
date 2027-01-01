"""Units of later waves made beside kept units of earlier ones: waves.py <pionc> <empty dir>.

A package of four groups of files and more has its units in waves: the groups,
the instances they ask for, then the instances those ask for. After an edit a
process that makes a unit of the second wave has to know what the kept units of
the first asked for too, which it reads from files the main process writes."""
import os
import re
import shutil
import subprocess
import sys

PIONC, TMP = sys.argv[1:]
FILES = 330
# The units after the groups: two waves of four and the last.
LATER = 9


def source(i, new):
    """File i; with `new` it asks for instances nothing asked for before."""
    more = "".join(f" + deep((n, {k}, \"{'x' * k}\"), pick{k}).length()" for k in range(4)) if new else ""
    return f"""fn own{i}(n : Int) -> Int {{ let mut i = n; while i > 9 {{ i = i / 3 }}; i }}
struct S{i} {{ n : Int }}
pub fn user{i}(n : Int) -> Int {{ own{i}(n) + deep(S{i}::{{ n }}, n).length(){more}{" + twice(S%d::{ n }, 1.5).length()" % i if new else ""} }}
"""


COMMON = """fn twice[T, U](x : T, y : U) -> Array[(T, U)] { let mut out : Array[(T, U)] = []; while out.length() < 2 { out.push((x, y)) }; out }
fn deep[T, U](x : T, y : U) -> Array[(T, U)] { let mut n = 0; while n < 9 { n = n + twice(y, x).length() }; twice(x, y) }
let pick0 : Int = 1
let pick1 : String = "a"
let pick2 : Double = 1.5
let pick3 : Bool = true
"""


def write(path, text):
    path = os.path.join(TMP, path)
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


def build(cache, jobs):
    cache_dir = os.path.join(TMP, cache)
    _seed_ccver(cache_dir)
    env = dict(os.environ, PION_NO_PROVENANCE="1", PION_CAS_TRACE="1", PION_CACHE_DIR=cache_dir)
    out = os.path.join(TMP, cache + "_out")
    done = subprocess.run([PIONC, "build", "--release", "--jobs", str(jobs), "-o", out, "app"],
                          cwd=TMP, env=env, capture_output=True, text=True)
    if done.returncode:
        sys.exit(f"FAIL waves: {cache}, --jobs {jobs}\n{done.stdout}{done.stderr}")
    units = re.search(r"^\[cas\] units=lib made=(\d+)/(\d+)", done.stderr, re.M)
    with open(out, "rb") as f:
        return f.read(), int(units[1]), int(units[2])


write("lib/pion.toml", '[package]\nname = "lib"\n')
write("lib/src/common.pion", COMMON)
for n in range(FILES):
    write(f"lib/src/f{n:03}.pion", source(n, False))
write("app/pion.toml", '[package]\nname = "app"\n[dependencies]\nlib = { path = "../lib" }\nside = { path = "../side" }\n')
write("side/pion.toml", '[package]\nname = "side"\n')
write("side/src/side.pion", "pub fn side() -> Int { 1 }\n")
write("app/src/main.pion", 'import "lib"\nimport "side"\nfn main(w : World) -> Unit { io_println(w, (side::side() + lib::user1(3) + lib::user300(4)).to_string()) }\n')
build("warm", 4)
# Files of two groups, so that the first wave has two units to make and forks, and
# another package, since processes are only forked for two and more.
write("side/src/side.pion", "pub fn side() -> Int { 2 }\n")
for n in (1, FILES - 1):
    write(f"lib/src/f{n:03}.pion", source(n, True))
warm, made, units = build("warm", 4)
groups = units - LATER
if groups < 4 or made < 6 or made > units - 2:
    sys.exit(f"FAIL waves: {made} of {units} units made: the edit has to leave groups and make units of the second wave")
if build("cold", 1)[0] != warm:
    sys.exit("FAIL waves: another program than from an empty cache")
print(f"PASS waves: {made} of {units} units made after an edit, {groups} groups of files")
