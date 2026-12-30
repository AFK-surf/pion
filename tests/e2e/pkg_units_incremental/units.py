"""The edits and comparisons of run_e2e.sh: units.py <pionc> <empty dir>."""
import glob
import os
import random
import re
import shutil
import subprocess
import sys

PIONC, TMP = sys.argv[1:]
SEED = int(os.environ.get("PION_UNITS_SEED", "20261225"))
FILES = 120
JOBS = (1, 4, 2, 8)
# A unit is cut into slices by the lines of its functions: comments make one long.
LONG = "  //\n" * 500
LIB = os.path.join(TMP, "lib")


def source(i, v):
    """File i. Each number of v decides one body or value."""
    a, b, c = (i + 1) % FILES, (i + 9) % FILES, (i + 21) % FILES
    blank = "\n" * v[0]
    keep = "let fs = [f]; i + fs[0](i)" if v[1] % 2 else "i + f(i)"
    push = "xs.push(i); " if v[2] % 2 else ""
    panics = f'if i > {90 + v[3]} {{ panic("no") }}; '
    sets = f"T{b}[0] = n; " if v[8] % 2 else ""
    extra = f"fn extra{i}(n : Int) -> Int {{ n + {v[7]} }}\n" if v[7] else ""
    return f"""{blank}let K{i} : Int = {v[4]}
let T{i} : Array[Int] = made{i}(3)
fn made{i}(n : Int) -> Array[Int] {{ let mut i = n; while i > 9 {{ i = i / 2 }}; [i, {v[5]}] }}
fn small{i}(n : Int) -> Int {{
{LONG}  n * {v[6] + 2} + 1
}}
fn each{i}(n : Int, f : (Int) -> Int) -> Int {{ let mut i = n; while i > 9 {{ i = i / 3 }}; {keep} }}
fn reads{i}(xs : Array[Int], n : Int) -> Int {{ let mut i = n; while i > 9 {{ i = i / 3 }}; {push}i + xs.length() }}
fn twice{i}[T](x : T, n : Int) -> Array[T] {{ let mut i = n; while i > 9 {{ i = i / 3 }}; {panics}[x, x] }}
fn sets{i}(n : Int) -> Int {{ let mut i = n; while i > 9 {{ i = i / 3 }}; {sets}i }}
{extra}pub fn user{i}(n : Int) -> Int {{
  let xs = [n, small{a}(n)]
  let mut sum = K{b} + T{c}[1] + each{b}(n, fn(k) {{ k + n }}) + twice{c}(n, 2).length()
  for k in 0..<xs.length() {{ sum = sum + xs[k] + reads{a}(xs, n) }}
  sum + twice{a}("s", n).length() + sets{i}(n)
}}
"""


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


SLICES = []


def packs(cache):
    return sorted(glob.glob(os.path.join(TMP, cache, "ssa", "*.pack")))


def build(cache, out, jobs):
    """(the program's bytes, units made of the package, units, files checked)
    SLICES gets how many slices were made, and how many there are in the units made."""
    env = dict(os.environ, PION_CACHE_DIR=os.path.join(TMP, cache))
    out = os.path.join(TMP, out)
    done = subprocess.run([PIONC, "build", "--release", "--jobs", str(jobs), "-o", out, "app"],
                          cwd=TMP, env=env, capture_output=True, text=True)
    if done.returncode:
        sys.exit(f"FAIL (seed {SEED}): build\n{done.stdout}{done.stderr}")
    units = re.search(r"^\[cas\] units=\S+ made=(\d+)/(\d+)", done.stderr, re.M)
    if not units:
        sys.exit(f"FAIL: no line of units made\n{done.stderr}")
    for made, count in re.findall(r"^\[cas\] slices=\S+ made=(\d+)/(\d+)", done.stderr, re.M):
        SLICES.append((int(made), int(count)))
    with open(out, "rb") as f:
        checked = re.search(r"^\[cas\] checked=\S+ files=(\d+)/", done.stderr, re.M)
        return f.read(), int(units[1]), int(units[2]), int(checked[1]) if checked else FILES


_REC_CACHE = {}


def records(cache, use_cache=False):
    """The `.asks` records of a cache by package key, with the package's objects."""
    found = {}
    base = cache if os.path.isabs(cache) else os.path.join(TMP, cache)
    for path in glob.glob(os.path.join(base, "usig", "*.rec")):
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
            if name.endswith(".asks"):
                with open(os.path.join(base, "obj", name[:-5] + ".objs"), "rb") as f:
                    parsed[name] = (data[end + 1:at - 1], f.read())
        if key is not None:
            _REC_CACHE[key] = parsed
        found.update(parsed)
    return found


def hurt_records(cache, places):
    """Moves every body one line down in the records, with check sums that fit, if
    `places`, else changes the digests of the declarations of every file."""
    hurt = 0

    def digest(m):
        nonlocal hurt
        hurt += 1
        return m[1] + (b"0" if m[2] != b"0" else b"1")

    def row(m):
        nonlocal hurt
        ns = [int(n) for n in m[2].split()[:-1]]
        hurt += (len(ns) - 2) // 7
        ns[2::7] = [n + 1 for n in ns[2::7]]
        total = 0
        for n in ns:
            total = (total * 31 + n % 1000003) % 1000003
        return m[1] + b" ".join(b"%d" % n for n in ns + [total])

    for path in glob.glob(os.path.join(TMP, cache, "usig", "*.rec")):
        with open(path, "rb") as f:
            data = f.read()
        at = data.index(b"\n") + 1
        out = data[:at]
        while data[at:at + 4] != b"end\n":
            end = data.index(b"\n", at)
            name, size = data[at:end].rsplit(b" ", 1)
            body = data[end + 1:end + 1 + int(size)]
            body = re.sub(rb"(?m)^(E\d+ #bodies )(.*)$", row, body) if places else re.sub(rb"(?m)^(P)([0-9a-f])", digest, body)
            out += name + b" %d\n" % len(body) + body + b"\n"
            at = end + 1 + int(size) + 1
        with open(path, "wb") as f:
            f.write(out + data[at:])
    return hurt


def known(v):
    """What the record knows of functions stays about functions that are there, and
    does not grow with the number of edits."""
    path = os.path.join(LIB, "src", "f05.pion")

    def facts(name, step):
        have = set(records("warm", use_cache=True))
        write(path, source(5, v[5]) + f"""pub fn list(n : Int) -> Array[Int] {{ let mut i = n; while i > 9 {{ i = i / 3 }}; if i > {step} {{ {name}(i) }} else {{ other(i) }} }}
fn {name}(n : Int) -> Array[Int] {{ [n] }}
fn other(n : Int) -> Array[Int] {{ [n, n] }}
""")
        warm, _, _, checked = build("warm", "warm_out", 4)
        if step in (3, 9) and warm != build(f"known{step}", "cold_out", 4)[0]:
            sys.exit(f"FAIL (seed {SEED}): another program after {step} edits of one body")
        new = [body for key, (body, _) in records("warm", use_cache=True).items() if key not in have]
        if len(new) != 1:
            sys.exit(f"FAIL (seed {SEED}): {len(new)} new records of the package")
        return checked, re.findall(rb"(?m)^H.*$", new[0])

    def about(rows):
        return {re.sub(rb"[+-][^+-]*$", b"", fact).decode() for row in rows for fact in row[1:].split()}

    facts("gone", 0)
    _, rows = facts("gone", 1)
    if not {"list", "gone"} <= about(rows):
        sys.exit(f"FAIL: the record does not know what `gone` returns: {rows[5]}")
    facts("came", 2)
    seen = []
    for step in range(3, 10):
        checked, rows = facts("came", step)
        if checked == FILES:
            sys.exit(f"FAIL (seed {SEED}): every file checked for the edit of a body")
        seen.append(rows)
    if "gone" in about(rows) or not {"list", "came", "other"} <= about(rows):
        sys.exit(f"FAIL: the record knows of {sorted(about(rows))}")
    if any(rows != seen[0] for rows in seen):
        sys.exit(f"FAIL: what the record knows changes with every edit: {[rows[5] for rows in seen]}")
    write(path, source(5, v[5]))


def main():
    rng = random.Random(SEED)
    v = [[0] * 9 for _ in range(FILES)]
    write(os.path.join(LIB, "pion.toml"), '[package]\nname = "lib"\nversion = "0.1.0"\n')
    for i in range(FILES):
        write(os.path.join(LIB, "src", f"f{i:02}.pion"), source(i, v[i]))
    write(os.path.join(TMP, "app", "pion.toml"),
          '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nlib = { path = "../lib" }\n')
    calls = "\n".join(f"  sum = sum + lib::user{i}({i})" for i in range(FILES))
    write(os.path.join(TMP, "app", "src", "main.pion"),
          f'import "lib"\n\nfn main(world : World) -> Unit {{\n  let mut sum = 0\n{calls}\n  io_println(world, sum.to_string())\n}}\n')
    _, made, count, _ = build("warm", "warm_out", 4)
    if made != count:
        sys.exit(f"FAIL: an empty cache spared {count - made} of {count} units")
    if len(SLICES) < 3 or len(packs("warm")) != len(SLICES) or any(m != n or n < 3 for m, n in SLICES):
        sys.exit(f"FAIL: units cut into slices from an empty cache: {SLICES}, {len(packs('warm'))} packs")
    cut = []
    spared = few = 0
    for step in range(13):
        i = rng.randrange(FILES)
        # Each kind of edit in turn; the last adds a declaration, which every unit sees.
        kind = [1, 2, 3, 4, 5, 6, 0, 8, 1, 2, 3, 6, 7][step]
        v[i][kind] += 1
        write(os.path.join(LIB, "src", f"f{i:02}.pion"), source(i, v[i]))
        jobs = JOBS[step % len(JOBS)]
        SLICES.clear()
        warm, made, count, checked = build("warm", "warm_out", jobs)
        if kind < 7:
            cut += SLICES
        cold, _, _, _ = build(f"cold{step}", "cold_out", 4)
        at = f"(seed {SEED}, edit {step} of kind {kind} in f{i:02}, --jobs {jobs})"
        if warm != cold:
            sys.exit(f"FAIL {at}: another program than from an empty cache")
        have = records("warm", use_cache=True)
        for name, want in records(f"cold{step}").items():
            if have.get(name) != want:
                sys.exit(f"FAIL {at}: another record or other objects for {name}")
        print(f"  edit {step} of kind {kind}: {made} of {count} units, {checked} of {FILES} files checked")
        if kind < 7:
            if made * 2 > count:
                sys.exit(f"FAIL {at}: made {made} of {count} units again")
            spared += count - made
            if checked < FILES:
                few += 1
    made, count = (sum(n) for n in zip(*cut))
    if made * 2 > count:
        sys.exit(f"FAIL (seed {SEED}): edits of a body made {made} of {count} slices of the units they reach")
    print(f"  edits of a body: {made} of {count} slices of the units they reach")
    # Damaged packs give nothing, not a wrong program.
    for n, path in enumerate(packs("warm")):
        with open(path, "r+b") as f:
            size = os.path.getsize(path)
            f.seek(size * (n + 1) // 8)
            was = f.read(1)
            f.seek(-1, 1)
            f.write(b"1" if was != b"1" else b"2")
    for i in range(0, FILES, 9):
        v[i][6] += 1
        write(os.path.join(LIB, "src", f"f{i:02}.pion"), source(i, v[i]))
    SLICES.clear()
    warm = build("warm", "warm_out", 4)[0]
    if any(m != n for m, n in SLICES):
        sys.exit(f"FAIL (seed {SEED}): slices taken from damaged packs: {SLICES}")
    if warm != build("damaged", "cold_out", 4)[0]:
        sys.exit(f"FAIL (seed {SEED}): another program after damaged packs")
    # Places of bodies that are not those of this text, or digests that are not those of
    # its declarations: every file is checked then, and nothing of them goes on.
    for places, what in ((True, "places"), (False, "digests")):
        if hurt_records("warm", places) < FILES:
            sys.exit(f"FAIL: the record has no {what} of bodies")
        v[3][6] += 1
        write(os.path.join(LIB, "src", "f03.pion"), source(3, v[3]))
        warm, _, _, checked = build("warm", "warm_out", 4)
        if checked != FILES or warm != build(f"hurt_{what}", "cold_out", 4)[0]:
            sys.exit(f"FAIL (seed {SEED}): {checked} files checked with wrong {what}, or another program")
        have = records("warm", use_cache=True)
        for name, want in records(f"hurt_{what}").items():
            if have.get(name) != want:
                sys.exit(f"FAIL (seed {SEED}): another record or other objects for {name} after wrong {what}")
    if few < 8:
        sys.exit(f"FAIL (seed {SEED}): only {few} edits of a body spared the check of other files")
    # Edits that are undone, all in other units: each costs what it does in a cache that has not seen the others.
    shutil.copytree(os.path.join(TMP, "warm"), os.path.join(TMP, "before"))
    costs = []
    for step in range(12):
        i = step * FILES // 12
        path = os.path.join(LIB, "src", f"f{i:02}.pion")
        write(path, source(i, v[i][:6] + [v[i][6] + 1] + v[i][7:]))
        if step in (0, 8, 11):
            shutil.copytree(os.path.join(TMP, "before"), os.path.join(TMP, f"alone{step}"))
            alone = build(f"alone{step}", "alone_out", 4)[1]
        costs.append(build("warm", "warm_out", 4)[1])
        if step in (0, 8, 11) and costs[-1] != alone:
            sys.exit(f"FAIL (seed {SEED}): after {step} undone edits another made {costs[-1]} units, and {alone} without them")
        write(path, source(i, v[i]))
    print(f"  12 undone edits: {costs} units")
    known(v)
    print(f"PASS pkg_units_incremental: 13 edits, {spared} units spared")


main()
