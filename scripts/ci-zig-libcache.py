"""CI only: link through Zig with the libraries Zig builds for a target
(C runtime start files, libc / MinGW CRT, import libraries, compiler-rt)
kept as plain files in a cache that actions/cache can restore.

Zig's own cache ($ZIG_GLOBAL_CACHE_DIR) keys those builds on inode numbers,
so after an actions/cache restore it always misses and rebuilds them
(~40 s for MinGW on a CI runner). This wrapper sits in front of `zig cc` /
`zig c++` links (scripts/ci-cross-zig.sh installs it as the `zig` pionc
runs; compiles and every other sub-command go straight to Zig):

- key: the Zig version and every link argument that is not an input file or
  the output path (target, -O level, -g, -static, -l libraries, flags);
- miss: link normally with `-v`, read the linker command line (`ld.lld` /
  `lld-link`), copy every file it takes from Zig's cache into
  <cache>/<key>/ with a manifest (start files before the first input, the
  rest after, in order, with their SHA-256), then link again from those
  files (`-nostdlib -nostartfiles`) into a scratch file and require it to
  be byte-for-byte the normal output; any difference, an unparsable `-v`
  output or a library outside the allow list keeps the normal output and
  writes no cache entry;
- hit: link with `-nostdlib -nostartfiles` and the cached files (each
  checked against its SHA-256 first; a mismatch falls back to the normal
  link);
- a miss that may not build libraries (pull requests and the merge queue,
  or past the time budget) links from the entry of a link with the same
  libraries when there is one: the same arguments but for linker flags
  (`-Wl,...`, `-Xlinker x`), which do not choose the libraries Zig builds.
  That link is not byte-verified, but Zig still parses every flag and
  ld.lld still links and the program still runs, so a change to the link
  line pionc emits is tested before it reaches `main` instead of being
  SKIPPED; a failure fails the step.

usage (from the `zig` shim): ci-zig-libcache.py <real-zig> <cache-dir> cc|c++ <args...>"""
import hashlib, json, os, shlex, shutil, subprocess, sys, tempfile, time

real, cache = sys.argv[1], sys.argv[2]
args = sys.argv[3:]
# Libraries Zig provides from its own libc builds; any other -l means a
# system library from a sysroot, which this cache does not model.
ZIG_LIBS = {"c", "m", "pthread", "dl", "rt", "util", "ws2_32", "kernel32", "ntdll", "userenv", "advapi32",
            "bcrypt", "shell32", "ole32", "user32", "gdi32", "synchronization", "mswsock", "iphlpapi",
            "dbghelp", "psapi", "secur32", "crypt32", "ucrt", "msvcrt", "mingw32", "mingwex", "unwind",
            "c++", "c++abi", "gcc", "gcc_s", "gcc_eh"}


def run_real(extra_front=(), extra_back=(), out=None, drop_libs=False):
    a = list(args)
    if drop_libs:
        # Zig treats a libc -l (m, pthread, ws2_32, ...) as "link libc" and
        # would add (and build) its own copies again: the cached files
        # already include whatever those resolved to.
        a = [x for x in a if not x.startswith("-l")]
    if out is not None:
        i = a.index("-o")
        a[i + 1] = out
    return subprocess.run([real, a[0]] + list(extra_front) + a[1:] + list(extra_back))


def plain():
    os.execv(real, [real] + args)


# Exit status of a link this wrapper declines to run (scripts/ci-cross-zig.sh
# turns it into a SKIPPED step, never a failure).
SKIP_STATUS = 75


def budget_skip(what, fallback=False):
    """A link Zig would have to build libraries for (a cache miss) runs
    only when allowed: never with PION_CI_ZIG_MISS=skip (pull requests have
    no cache to fill), and not after PION_CI_ZIG_START_BY (epoch seconds),
    so a cold build cannot push the job past its time limit; the entries
    stored so far are kept for the next run to continue from. With
    `fallback` (an exact miss), a link with the same libraries is tried
    first (link_same_libs)."""
    reason = None
    if os.environ.get("PION_CI_ZIG_MISS") == "skip":
        reason = "cache miss on a pull request"
    else:
        start_by = os.environ.get("PION_CI_ZIG_START_BY", "")
        if start_by.isdigit() and time.time() > int(start_by):
            reason = "cache miss past the job's time budget"
    if reason is None:
        return
    if fallback:
        link_same_libs(reason)
    os.makedirs(cache, exist_ok=True)
    with open(os.path.join(cache, ".skipped"), "a") as f:
        f.write("%s: %s\n" % (what, reason))
    print("SKIPPED: zig cross link (%s; %s)" % (reason, what), file=sys.stderr)
    sys.exit(SKIP_STATUS)


def output_path():
    return args[args.index("-o") + 1] if "-o" in args and args.index("-o") + 1 < len(args) else None


out_path = output_path()
if not out_path or any(a in ("-c", "-S", "-E", "-M", "-MM", "-v", "-###") for a in args):
    plain()
libs = [a[2:] for a in args if a.startswith("-l")]
if any(l not in ZIG_LIBS for l in libs) or "-nostdlib" in args or "-nostartfiles" in args:
    print("ci-zig-libcache: link not modelled (system library or -nostdlib), linking normally", file=sys.stderr)
    budget_skip("unmodelled link")
    plain()

inputs = set()
key_parts = []
lib_parts = []  # key_parts without linker flags: what picks Zig's libraries
skip = False
xlinker = False
for i, a in enumerate(args):
    if skip:
        skip = False
        continue
    if a == "-o":
        skip = True
        continue
    if not a.startswith("-") and os.path.isfile(a):
        inputs.add(os.path.abspath(a))
        continue
    if a.startswith("@"):
        plain()  # response files: not modelled
    key_parts.append(a)
    if xlinker:
        xlinker = False
    elif a == "-Xlinker":
        xlinker = True
    elif not a.startswith("-Wl,"):
        lib_parts.append(a)
ver = subprocess.run([real, "version"], capture_output=True, text=True).stdout.strip()
key = hashlib.sha256(("zig-libcache-v1\0" + ver + "\0" + "\0".join(key_parts)).encode()).hexdigest()[:24]
lib_key = hashlib.sha256(("zig-libcache-libs-v1\0" + ver + "\0" + "\0".join(lib_parts)).encode()).hexdigest()[:24]
entry = os.path.join(cache, key)
manifest = os.path.join(entry, "manifest.json")
# <cache>/.by-libs/<lib_key>: the name of an entry whose link has the same
# libraries (written on every hit and store), for link_same_libs.
by_libs = os.path.join(cache, ".by-libs", lib_key)


def note_same_libs():
    try:
        if not (os.path.isfile(by_libs) and open(by_libs).read() == key):
            os.makedirs(os.path.dirname(by_libs), exist_ok=True)
            tmp = "%s.%d" % (by_libs, os.getpid())
            with open(tmp, "w") as f:
                f.write(key)
            os.replace(tmp, by_libs)
    except OSError:
        pass


def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def record(how):
    """PION_CI_ZIG_LIBCACHE_LOG=<file>: one line per link (key, SHA-256 of
    the inputs, of the output, hit / stored / normal) to compare runs."""
    log = os.environ.get("PION_CI_ZIG_LIBCACHE_LOG")
    if log:
        h = hashlib.sha256()
        for p in sorted(inputs):
            h.update(sha(p).encode())
        o = out_path if os.path.exists(out_path) else out_path + ".exe"
        with open(log, "a") as f:
            f.write("%s %s %s %s %s\n" % (key, h.hexdigest()[:16], sha(o)[:16], how, os.path.basename(out_path)))


def what_target():
    return " ".join(key_parts[:4])


def link_same_libs(reason):
    """An exact miss that may not build libraries: link from the entry of a
    link with the same libraries (only its linker flags differ) and exit
    with that link's status. Without such an entry, return (SKIPPED)."""
    global entry
    try:
        other = open(by_libs).read().strip()
    except OSError:
        return
    e = os.path.join(cache, other)
    mf = os.path.join(e, "manifest.json")
    if not other or not os.path.isfile(mf):
        return
    m = json.load(open(mf))
    if not all(os.path.isfile(os.path.join(e, n)) and sha(os.path.join(e, n)) == h for n, h in m["head"] + m["tail"]):
        return
    entry = e
    r = cached_link(m, out_path)
    print("ci-zig-libcache: %s for %s; linked from entry %s with the same libraries (link flags differ, not byte-verified): exit %d"
          % (reason, key, other, r.returncode), file=sys.stderr)
    if r.returncode == 0:
        record("same-libs")
    else:
        os.makedirs(cache, exist_ok=True)
        with open(os.path.join(cache, ".same-libs-failed"), "a") as f:
            f.write("link of %s failed (exit %d) from entry %s with the same libraries\n" % (what_target(), r.returncode, other))
    sys.exit(r.returncode if r.returncode != SKIP_STATUS else 1)


def cached_link(m, out):
    head = [os.path.join(entry, n) for n, _ in m["head"]]
    tail = [os.path.join(entry, n) for n, _ in m["tail"]]
    if m.get("linker") == "ld.lld" and any(".so" in n for n, _ in m["tail"]):
        # Zig moves archive inputs ahead of the shared objects; `-l:<path>`
        # keeps them where the normal link has them (after the libc stubs).
        # (Zig refuses an absolute path after -l:, so each archive's own
        # directory goes on the search path.)
        # Zig links its libc stubs `--as-needed` whatever the arguments say,
        # but files given on the command line take the `-Wl,--[no-]as-needed`
        # state the arguments leave (pionc ends `-lm` with
        # `-Wl,--no-as-needed`): set it as the normal link has it.
        t2 = ["-Wl,--as-needed"]
        for t in tail:
            t2 += ["-L" + os.path.dirname(t), "-l:" + os.path.basename(t)] if t.endswith(".a") else [t]
        tail = t2
    return run_real(["-nostdlib", "-nostartfiles"] + m.get("extra", []) + head, tail, out=out, drop_libs=True)


if os.path.isfile(manifest):
    m = json.load(open(manifest))
    if all(os.path.isfile(os.path.join(entry, n)) and sha(os.path.join(entry, n)) == h for n, h in m["head"] + m["tail"]):
        r = cached_link(m, out_path)
        if r.returncode == 0:
            print("ci-zig-libcache: hit %s (%s)" % (key, m["target"]), file=sys.stderr)
            note_same_libs()
            record("hit")
            sys.exit(0)
    print("ci-zig-libcache: unusable entry %s, linking normally" % key, file=sys.stderr)
    budget_skip("entry %s" % key)
    plain()

budget_skip("entry %s" % key, fallback=True)
mark = os.environ.get("PION_CI_ZIG_COLD_MARK")
if mark:
    # scripts/ci-cross-zig.sh: a step killed at PION_CI_ZIG_DEADLINE after a
    # cold build is SKIPPED (the cache is filling), otherwise it fails.
    with open(mark, "a") as f:
        f.write("%s %s\n" % (key, " ".join(key_parts[:4])))
# Miss: the normal link, verbose, so the linker line names Zig's files.
r = subprocess.run([real, args[0], "-v"] + args[1:], capture_output=True, text=True)
sys.stdout.write(r.stdout)
if r.returncode != 0:
    sys.stderr.write(r.stderr)
    sys.exit(r.returncode)
zcache = os.path.realpath(os.environ.get("ZIG_GLOBAL_CACHE_DIR", ""))
def link_output(l):
    t = shlex.split(l)
    for i, x in enumerate(t):
        if x == "-o" and i + 1 < len(t):
            return t[i + 1]
        if x.startswith(("-OUT:", "/OUT:")):
            return x[5:]
    return None
# With a cold Zig cache, `-v` also shows the links Zig runs to build its own
# libraries (glibc stubs, crt1.o) before the final one: take the line whose
# output is this link's output (else the last one: Zig runs its own first;
# the byte-for-byte check below rejects a wrong pick).
want = os.path.realpath(out_path)
lines = [l for l in r.stderr.splitlines() if l.startswith(("ld.lld ", "lld-link "))]
line = next((l for l in lines if link_output(l) and os.path.realpath(link_output(l)) == want), lines[-1] if lines else None)
if not line or not zcache:
    print("ci-zig-libcache: no linker line in `zig -v` output; not cached", file=sys.stderr)
    record("normal")
    sys.exit(0)
head, tail, seen_input = [], [], False
for tok in shlex.split(line):
    p = os.path.realpath(tok) if os.path.isabs(tok) else None
    if p and os.path.abspath(tok) in inputs:
        seen_input = True
    elif p and p.startswith(zcache + os.sep) and os.path.isfile(p):
        (tail if seen_input else head).append(p)
if not head and not tail:
    record("normal")
    sys.exit(0)
extra = []
if line.startswith("lld-link "):
    # Without libc Zig no longer picks the MinGW entry point: name the one
    # the normal link used (console executables: mainCRTStartup).
    if "-shared" in args:
        record("normal")
        sys.exit(0)
    ent = [t[len("-ENTRY:"):] for t in shlex.split(line) if t.startswith("-ENTRY:")]
    extra = ["-Wl,--entry=" + (ent[0] if ent else "mainCRTStartup")]
os.makedirs(cache, exist_ok=True)
tmp = tempfile.mkdtemp(dir=cache, prefix=".new-")
names = {}
def put(p):
    # Same base name as in Zig's cache (one directory per file): names can
    # end up in the output (symbol table file entries).
    n = "%02d/%s" % (len(names), os.path.basename(p))
    os.makedirs(os.path.join(tmp, "%02d" % len(names)))
    shutil.copyfile(p, os.path.join(tmp, n))
    names[p] = n
    return (n, sha(os.path.join(tmp, n)))
m = {"target": " ".join(key_parts[:4]), "zig": ver, "linker": line.split(" ", 1)[0], "extra": extra, "head": [put(p) for p in head], "tail": [put(p) for p in tail]}
# Verify before publishing: the cached-file link must equal the normal one.
saved_entry = entry
entry = tmp
probe = out_path + ".libcache-probe"
ok = cached_link(m, probe).returncode == 0 and open(probe, "rb").read() == open(out_path, "rb").read()
dbg = os.environ.get("PION_CI_ZIG_LIBCACHE_DEBUG", "")
if not ok and os.path.isdir(dbg) and os.path.exists(probe):
    shutil.copyfile(probe, os.path.join(dbg, key + ".cached"))
    shutil.copyfile(out_path, os.path.join(dbg, key + ".normal"))
for p in (probe, probe + ".exe"):
    if os.path.exists(p):
        os.unlink(p)
if not ok:
    print("ci-zig-libcache: cached-file link differs from the normal link for %s; not cached" % key, file=sys.stderr)
    if os.environ.get("PION_CI_ZIG_LIBCACHE_DEBUG"):
        a = [x for x in args if not x.startswith("-l")]
        i = a.index("-o")
        a[i + 1] = probe
        real_args = args
        args = args + ["-v"]
        rv = cached_link(m, probe)
        args = real_args
        print("  args: %s" % " ".join(args), file=sys.stderr)
        def norm(l):
            return [os.path.basename(t) if os.path.isabs(t) else t for t in shlex.split(l)]
        print("  normal: %s" % " ".join(norm(line)), file=sys.stderr)
    shutil.rmtree(tmp, ignore_errors=True)
    record("normal")
    sys.exit(0)
json.dump(m, open(os.path.join(tmp, "manifest.json"), "w"), indent=1)
try:
    os.rename(tmp, saved_entry)
except OSError:
    # Another link stored the same key first (parallel targets): keep it.
    shutil.rmtree(tmp, ignore_errors=True)
    if not os.path.isfile(os.path.join(saved_entry, "manifest.json")):
        raise
    print("ci-zig-libcache: %s already stored by another link" % key, file=sys.stderr)
    record("stored")
    sys.exit(0)
print("ci-zig-libcache: stored %s (%s), verified byte-for-byte" % (key, m["target"]), file=sys.stderr)
note_same_libs()
record("stored")
sys.exit(0)
