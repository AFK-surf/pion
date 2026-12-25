"""Differential test of `pionc diag deps` against `readelf` on structurally
mutated ELF64 executables (SPEC.md §6.1).

Seeds are real dynamically linked executables (built here with the host C
compiler, plus any given on the command line). Each variant rewrites, in
place, one structural field the loader and `readelf` read: a program header
(type changed, copied over another one, size zeroed), a `.dynamic` entry
(tag changed to another dependency-related tag, copied over another entry,
value zeroed / set to a small or a top-bit value), an `Elf64_Verneed` /
`Elf64_Vernaux` field (count, version, `vn_next` / `vna_next`, name), or the
first byte of the interpreter path.

Criterion per variant: `pionc diag deps --json` either fails with
`E_DIAG_DEPS_FORMAT`, or the dependencies, interpreter and `GLIBC_*`
versions it reports include everything `readelf -lWdV` shows (a gate must
never pass something the reference tool can see).

usage: python3 diff_readelf.py <pionc> <workdir> <count> [seed-elf ...]
       (count 0 = every variant; otherwise an evenly spread sample)"""
import json, os, re, shutil, struct, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

pionc, work, count = sys.argv[1], sys.argv[2], int(sys.argv[3])
seeds = [s for s in sys.argv[4:] if os.path.isfile(s)]
readelf = shutil.which("readelf") or shutil.which("llvm-readelf")
if not readelf:
    print("[SKIP] diag deps vs readelf: no readelf on PATH")
    sys.exit(0)
os.makedirs(work, exist_ok=True)

C_SRC = r'''
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
static void *run(void *a) { return a; }
int main(int argc, char **argv) {
  pthread_t t; void *r;
  pthread_create(&t, 0, run, argv); pthread_join(t, &r);
  void *h = dlopen("libz.so.1", RTLD_LAZY);
  char buf[64]; memcpy(buf, argv[0], 8); buf[8] = 0;
  printf("%s %g %p\n", buf, cbrt((double)argc), h);
  return 0;
}
'''
cc = shutil.which("cc") or shutil.which("gcc") or shutil.which("clang")
if cc:
    src = os.path.join(work, "seed.c")
    open(src, "w").write(C_SRC)
    for flags, name in ((["-O1"], "seed_pie"), (["-O1", "-no-pie"], "seed_nopie"), (["-O1", "-Wl,-z,now"], "seed_now")):
        out = os.path.join(work, name)
        if subprocess.run([cc] + flags + [src, "-o", out, "-ldl", "-lpthread", "-lm"], capture_output=True).returncode == 0:
            seeds.append(out)
if not seeds:
    print("[SKIP] diag deps vs readelf: no C compiler to build seeds")
    sys.exit(0)


def u16(b, o): return struct.unpack_from("<H", b, o)[0]
def u32(b, o): return struct.unpack_from("<I", b, o)[0]
def u64(b, o): return struct.unpack_from("<Q", b, o)[0]


def layout(b):
    """Field offsets of one seed: phdrs, dynamic entries, verneed records."""
    phoff, phnum = u64(b, 32), u16(b, 56)
    phdrs = [phoff + 56 * i for i in range(phnum)]
    loads, dyn, interp = [], None, None
    for p in phdrs:
        t = u32(b, p)
        if t == 1:
            loads.append((u64(b, p + 16), u64(b, p + 32), u64(b, p + 8)))
        elif t == 2:
            dyn = (u64(b, p + 8), u64(b, p + 32))
        elif t == 3:
            interp = u64(b, p + 8)
    dents, vn_va, vn_num = [], None, 0
    if dyn:
        for i in range(dyn[1] // 16):
            o = dyn[0] + 16 * i
            dents.append(o)
            tag = u64(b, o)
            if tag == 0x6ffffffe: vn_va = u64(b, o + 8)
            if tag == 0x6fffffff: vn_num = u64(b, o + 8)
            if tag == 0: break
    vfields = []
    if vn_va is not None:
        vo = next((off + vn_va - va for va, sz, off in loads if va <= vn_va < va + sz), None)
        n = 0
        while vo is not None and n < vn_num and n < 64:
            vfields += [(vo, 2), (vo + 2, 2), (vo + 12, 4)]
            cnt, aux = u16(b, vo + 2), u32(b, vo + 8)
            a, ao = 0, vo + aux
            while a < cnt and a < 64:
                vfields += [(ao + 8, 4), (ao + 12, 4)]
                nxt = u32(b, ao + 12)
                a += 1
                if not nxt: break
                ao += nxt
            nxt = u32(b, vo + 12)
            n += 1
            if not nxt: break
            vo += nxt
    return phdrs, dents, vfields, interp


def variants(seed):
    base = open(seed, "rb").read()
    phdrs, dents, vfields, interp = layout(base)
    out = []
    def mk(tag, edits):
        # Variants are kept as edits (memory: seeds can be megabytes).
        if any(base[off:off + len(data)] != data for off, data in edits):
            out.append((tag, edits))
    for i, p in enumerate(phdrs):
        for t in (0, 1, 2, 3, 6):
            mk("ph%d_type%d" % (i, t), [(p, struct.pack("<I", t))])
        mk("ph%d_filesz0" % i, [(p + 32, struct.pack("<Q", 0))])
        for k, q in enumerate(phdrs):
            if k != i:
                mk("ph%d_over_ph%d" % (i, k), [(q, base[p:p + 56])])
    tags = (0, 1, 5, 10, 0x6ffffffe, 0x6fffffff)
    for j, d in enumerate(dents):
        for t in tags:
            mk("dyn%d_tag%x" % (j, t), [(d, struct.pack("<Q", t))])
        for v in (0, 1, 0x8000000000000000):
            mk("dyn%d_val%x" % (j, v), [(d + 8, struct.pack("<Q", v))])
        for k, e in enumerate(dents):
            if k != j and abs(k - j) <= 3:
                mk("dyn%d_over_dyn%d" % (j, k), [(e, base[d:d + 16])])
    for off, w in vfields:
        for v in (0, 1, 2, 16, 32, 0xFFFF if w == 2 else 0xFFFFFFFF):
            mk("vn%x_w%d_%x" % (off, w, v), [(off, v.to_bytes(w, "little"))])
    if interp is not None:
        mk("interp_empty", [(interp, b"\0")])
    return out


BASES = {s: open(s, "rb").read() for s in seeds}
jobs = [(s, "orig", []) for s in seeds]
for s in seeds:
    for tag, edits in variants(s):
        jobs.append((s, tag, edits))
if count and len(jobs) > count + len(seeds):
    rest = jobs[len(seeds):]
    step = len(rest) / count
    jobs = jobs[:len(seeds)] + [rest[int(i * step)] for i in range(count)]

NEED = re.compile(r"\(NEEDED\)\s+Shared library: \[(.*)\]")
INTERP = re.compile(r"\[Requesting program interpreter: (.*)\]")
VER = re.compile(r"Name: (GLIBC_[0-9.]+)")


def run_batch(batch):
    paths = []
    for k, seed, tag, edits in batch:
        name = os.path.basename(seed)
        data = bytearray(BASES[seed])
        for off, chunk in edits:
            data[off:off + len(chunk)] = chunk
        p = os.path.join(work, "%d_%s__%s" % (k, name, tag))
        with open(p, "wb") as f:
            f.write(data)
        paths.append(p)
    try:
        try:
            r = subprocess.run(
                [pionc, "diag", "deps", "--batch", "--json"],
                input=("\n".join(paths) + "\n").encode("utf-8"),
                capture_output=True,
                timeout=60,
            )
        except subprocess.TimeoutExpired:
            return [(os.path.basename(seed), tag, "timeout") for _, seed, tag, _ in batch]
        if r.returncode not in (0, 1):
            return [("batch", "rc", "pionc rc=%d" % r.returncode)]
        lines = r.stdout.decode("utf-8", "replace").splitlines()
        if len(lines) != len(batch):
            return [("batch", "lines", "%d != %d" % (len(lines), len(batch)))]
        bad = []
        for (_, seed, tag, _), p, line in zip(batch, paths, lines):
            name = os.path.basename(seed)
            try:
                j = json.loads(line)
            except Exception:
                bad.append((name, tag, "pionc output is not JSON"))
                continue
            if j.get("ok") is False:
                if tag == "orig":
                    bad.append((name, tag, "a linker-made seed was rejected: %s" % j.get("error")))
                elif j.get("code") != "E_DIAG_DEPS_FORMAT":
                    bad.append((name, tag, "code %r" % j.get("code")))
                continue
            try:
                ref = subprocess.run([readelf, "-lWdV", p], capture_output=True, timeout=10)
            except subprocess.TimeoutExpired:
                bad.append((name, tag, "timeout"))
                continue
            txt = ref.stdout.decode("utf-8", "replace")
            for lib in NEED.findall(txt):
                if lib not in j["needed"]:
                    bad.append((name, tag, "readelf NEEDED %s missing from %s" % (lib, j["needed"])))
            for it in INTERP.findall(txt):
                # readelf escapes non-printable bytes (`^C`, `<C1>`): compare those
                # by presence, printable paths exactly.
                printable = all(32 <= ord(c) < 127 and c not in "^<>" for c in it)
                if j["interp"] is None or (printable and j["interp"] != it):
                    bad.append((name, tag, "readelf interpreter %r, pionc %r" % (it, j["interp"])))
            for v in VER.findall(txt):
                if v not in j["glibc_versions"]:
                    bad.append((name, tag, "readelf %s missing from %s" % (v, j["glibc_versions"])))
        return bad
    finally:
        for p in paths:
            if os.path.exists(p):
                os.unlink(p)


t0 = time.time()
indexed = [(k, seed, tag, edits) for k, (seed, tag, edits) in enumerate(jobs)]
workers = min(4, os.cpu_count() or 1)
n_batches = max(1, min(workers, len(indexed)))
batches = [indexed[i::n_batches] for i in range(n_batches)] if indexed else []
with ThreadPoolExecutor(max_workers=workers) as ex:
    results = list(ex.map(run_batch, batches))
bad = [x for res in results for x in res]
dt = time.time() - t0
for x in bad[:20]:
    print("BAD", x)
print("[%s] diag deps vs readelf: %d variants of %d seeds in %.1fs, %d failures" % (
    "PASS" if not bad else "FAIL", len(jobs), len(seeds), dt, len(bad)))
sys.exit(1 if bad else 0)
