"""The edits and comparisons of run_e2e.sh: units.py <pionc> <empty dir>."""
import glob
import os
import random
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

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
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, path)


SLICES = []


def packs(cache):
    return sorted(glob.glob(os.path.join(TMP, cache, "ssa", "*.pack")))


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


def _is_mutable_cache_file(name):
    return name.endswith(".lock") or name in ("index.tsv", ".last_orphan_sweep")


def _link_or_copy2(src, dst):
    if _is_mutable_cache_file(os.path.basename(src)):
        shutil.copy2(src, dst)
        return
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


def copytree_hl(src, dst):
    """Copy a directory tree using hard links for immutable files (fallback: copy2)."""
    os.makedirs(dst, exist_ok=True)
    for root, dirs, files in os.walk(src):
        rel = os.path.relpath(root, src)
        target_root = dst if rel == "." else os.path.join(dst, rel)
        for d in dirs:
            os.makedirs(os.path.join(target_root, d), exist_ok=True)
        for name in files:
            _link_or_copy2(os.path.join(root, name), os.path.join(target_root, name))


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


def build_in(tree, cache, out, jobs):
    """(the program's bytes, units made of the package, units, files checked, slices)"""
    cache_dir = os.path.join(TMP, cache)
    _seed_ccver(cache_dir)
    env = dict(os.environ, PION_CACHE_DIR=cache_dir)
    out_path = os.path.join(TMP, out)
    done = subprocess.run([PIONC, "build", "--release", "--jobs", str(jobs), "-o", out_path, "app"],
                          cwd=tree, env=env, capture_output=True, text=True)
    if done.returncode:
        sys.exit(f"FAIL (seed {SEED}): build\n{done.stdout}{done.stderr}")
    units = re.search(r"^\[cas\] units=\S+ made=(\d+)/(\d+)", done.stderr, re.M)
    if not units:
        sys.exit(f"FAIL: no line of units made\n{done.stderr}")
    slices = [(int(m), int(c)) for m, c in re.findall(r"^\[cas\] slices=\S+ made=(\d+)/(\d+)", done.stderr, re.M)]
    with open(out_path, "rb") as f:
        checked = re.search(r"^\[cas\] checked=\S+ files=(\d+)/", done.stderr, re.M)
        return f.read(), int(units[1]), int(units[2]), int(checked[1]) if checked else FILES, slices


def build(cache, out, jobs):
    """(the program's bytes, units made of the package, units, files checked)
    SLICES gets how many slices were made, and how many there are in the units made."""
    prog, made, count, checked, slices = build_in(TMP, cache, out, jobs)
    SLICES.extend(slices)
    return prog, made, count, checked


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


def snapshot_tree(tag):
    dst = os.path.join(TMP, f"snap_{tag}")
    copytree_hl(LIB, os.path.join(dst, "lib"))
    copytree_hl(os.path.join(TMP, "app"), os.path.join(dst, "app"))
    return dst


def known(v, pool, pending, cold_jobs):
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
        if step in (3, 9):
            tree = snapshot_tree(f"known{step}")
            def check_known(warm_b=warm, cache=f"known{step}", out=f"known{step}_out", t=tree, s=step):
                cold_b = build_in(t, cache, out, cold_jobs)[0]
                shutil.rmtree(t)
                if warm_b != cold_b:
                    return f"FAIL (seed {SEED}): another program after {s} edits of one body"
                return ""
            pending.append(pool.submit(check_known))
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
    ncpus = usable_cpus()
    env_workers = os.environ.get("PION_PKG_UNITS_WORKERS", "").strip()
    if env_workers.isdigit() and int(env_workers) >= 1:
        workers = int(env_workers)
    else:
        workers = max(1, min(4, ncpus // 2))
    cold_jobs = 1 if workers == 1 else (2 if ncpus >= 4 else 1)
    pending = []
    with ThreadPoolExecutor(workers) as pool:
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
            at = f"(seed {SEED}, edit {step} of kind {kind} in f{i:02}, --jobs {jobs})"
            have = dict(records("warm", use_cache=True))
            tree = snapshot_tree(f"cold{step}")

            def check_step(warm_b=warm, have_r=have, t=tree, cache=f"cold{step}", out=f"cold{step}_out", msg=at):
                cold_b = build_in(t, cache, out, cold_jobs)[0]
                if warm_b != cold_b:
                    shutil.rmtree(t)
                    return f"FAIL {msg}: another program than from an empty cache"
                for name, want in records(cache).items():
                    if have_r.get(name) != want:
                        shutil.rmtree(t)
                        return f"FAIL {msg}: another record or other objects for {name}"
                shutil.rmtree(t)
                return ""

            pending.append(pool.submit(check_step))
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
        dmg_tree = snapshot_tree("damaged")

        def check_damaged(warm_b=warm, t=dmg_tree):
            cold_b = build_in(t, "damaged", "damaged_out", cold_jobs)[0]
            shutil.rmtree(t)
            if warm_b != cold_b:
                return f"FAIL (seed {SEED}): another program after damaged packs"
            return ""

        pending.append(pool.submit(check_damaged))
        # Places of bodies that are not those of this text, or digests that are not those of
        # its declarations: every file is checked then, and nothing of them goes on.
        for places, what in ((True, "places"), (False, "digests")):
            if hurt_records("warm", places) < FILES:
                sys.exit(f"FAIL: the record has no {what} of bodies")
            v[3][6] += 1
            write(os.path.join(LIB, "src", "f03.pion"), source(3, v[3]))
            warm, _, _, checked = build("warm", "warm_out", 4)
            if checked != FILES:
                sys.exit(f"FAIL (seed {SEED}): {checked} files checked with wrong {what}, or another program")
            have = dict(records("warm", use_cache=True))
            htree = snapshot_tree(f"hurt_{what}")

            def check_hurt(warm_b=warm, have_r=have, t=htree, w=what, chk=checked):
                cold_b = build_in(t, f"hurt_{w}", f"hurt_{w}_out", cold_jobs)[0]
                if warm_b != cold_b:
                    shutil.rmtree(t)
                    return f"FAIL (seed {SEED}): {chk} files checked with wrong {w}, or another program"
                for name, want in records(f"hurt_{w}").items():
                    if have_r.get(name) != want:
                        shutil.rmtree(t)
                        return f"FAIL (seed {SEED}): another record or other objects for {name} after wrong {w}"
                shutil.rmtree(t)
                return ""

            pending.append(pool.submit(check_hurt))
        if few < 8:
            sys.exit(f"FAIL (seed {SEED}): only {few} edits of a body spared the check of other files")
        # Edits that are undone, all in other units: each costs what it does in a cache that has not seen the others.
        copytree_hl(os.path.join(TMP, "warm"), os.path.join(TMP, "before"))
        costs = []
        for step in range(12):
            i = step * FILES // 12
            path = os.path.join(LIB, "src", f"f{i:02}.pion")
            write(path, source(i, v[i][:6] + [v[i][6] + 1] + v[i][7:]))
            alone_fut = None
            if step in (0, 8, 11):
                atree = snapshot_tree(f"alone{step}")
                copytree_hl(os.path.join(TMP, "before"), os.path.join(TMP, f"alone{step}"))

                def run_alone(t=atree, cache=f"alone{step}", out=f"alone{step}_out"):
                    made_a = build_in(t, cache, out, cold_jobs)[1]
                    shutil.rmtree(t)
                    return made_a

                alone_fut = pool.submit(run_alone)
            costs.append(build("warm", "warm_out", 4)[1])
            if alone_fut is not None:
                got_c = costs[-1]

                def check_alone(fut=alone_fut, c=got_c, s=step):
                    alone = fut.result()
                    if c != alone:
                        return f"FAIL (seed {SEED}): after {s} undone edits another made {c} units, and {alone} without them"
                    return ""

                pending.append(pool.submit(check_alone))
            write(path, source(i, v[i]))
        print(f"  12 undone edits: {costs} units")
        known(v, pool, pending, cold_jobs)
        for fut in pending:
            err = fut.result()
            if err:
                sys.exit(err)
    print(f"PASS pkg_units_incremental: 13 edits, {spared} units spared")


main()
